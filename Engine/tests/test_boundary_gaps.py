"""A design whose edges really miss their faces is refused, although OpenCascade calls it valid."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

import cadquery as cq
from OCP.BRepCheck import BRepCheck_Analyzer

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

# A flared bell. OpenCascade fails to shell it to some thicknesses: a rim edge
# stays on the original surface, and its tolerance is raised to the thickness.
BELL = """
bell = (cq.Workplane("XZ").lineTo(15, 0).spline([(15.3, 14), (17.25, 26), (35, 40)], includeCurrent=True)
        .lineTo(0, 40).close().revolve(360, (0, 0, 0), (0, 1, 0)))
result = bell.faces(">Z").shell({thickness})
"""
# A box whose edges and vertices carry a great tolerance, one of whose edges
# misses a face by exactly `gap`, and one of whose vertices sits `stray` away.
BOX = """
from OCP.BRep import BRep_Builder, BRep_Tool
from OCP.gp import gp_Pnt, gp_Vec2d
result = cq.Solid.makeBox({side}, {side}, {side})
builder, face = BRep_Builder(), result.Faces()[0]
edge = face.Edges()[0]
trim = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
builder.UpdateEdge(edge.wrapped, trim.Translated(gp_Vec2d({gap}, 0)), face.wrapped, {tolerance})
for vertex in result.Vertices():
    builder.UpdateVertex(vertex.wrapped, {tolerance})
corner = result.Vertices()[-1]
x, y, z = corner.toTuple()
builder.UpdateVertex(corner.wrapped, gp_Pnt(x, y, z + {stray}), {tolerance})
"""


def box(side=20, gap=0.0, stray=0.0, tolerance=1.5):
    return BOX.format(side=side, gap=gap, stray=stray, tolerance=tolerance)


def spec(script, checking=True, **fields):
    value = {"title": "Part", "summary": "Boundary gap test.", "units": "mm", "script": script, **fields}
    if checking:
        value["checking"] = True
    return value


class BoundaryGapTests(unittest.TestCase):
    def assertRefused(self, script, gap, **options):
        with self.assertRaises(worker.ModelError) as caught:
            worker.build_shape(spec(script, **options.pop("fields", {})), **options)
        self.assertRegex(str(caught.exception), r"^The boundary of solid\[\d+\] is broken")
        failure, = caught.exception.diagnostic["failures"]
        self.assertAlmostEqual(failure["maxDeviation"], gap, places=6)
        return caught.exception

    def test_a_failed_shell_that_opencascade_calls_valid_is_refused(self):
        broken, thinner = (worker.build_shape(spec(BELL.format(thickness=thickness), checking=False)) for thickness in (2, 1.5))
        self.assertTrue(BRepCheck_Analyzer(broken.wrapped, True, False, True).IsValid())
        self.assertLess(broken.Volume(), thinner.Volume(), "The fixture's thicker wall has less material: its shell failed.")
        with self.assertRaises(worker.ModelError) as caught:
            worker.build_shape(spec(BELL.format(thickness=2)))
        message, diagnostic = str(caught.exception), caught.exception.diagnostic
        self.assertIn("solid[0]", message)
        self.assertIn("try another thickness", message)
        self.assertEqual(diagnostic["stage"], "native_validation")
        failure, = diagnostic["failures"]
        x, y, z = failure["maxDeviationPoint"]
        # The edge stays on the bell's own rim, about one thickness from where the shell ends.
        self.assertAlmostEqual(failure["maxDeviation"], 2, delta=0.05)
        self.assertGreater(z, 37)
        self.assertGreater((x * x + y * y) ** 0.5, 30)
        for sound in (1.5, -2):
            with self.subTest(thickness=sound):
                worker.build_shape(spec(BELL.format(thickness=sound)))

    def test_the_measured_gap_decides_and_not_the_tolerance(self):
        worker.build_shape(spec(box()))
        for name, value in (("gap", 0.09), ("stray", 0.09)):
            with self.subTest(accepted=name):
                worker.build_shape(spec(box(**{name: value})))
        for name in ("gap", "stray"):
            with self.subTest(refused=name):
                self.assertRefused(box(**{name: 0.11}), 0.11)

    def test_the_allowance_follows_the_solids_size_within_limits(self):
        # The diagonals are 173 and 1732 mm.
        worker.build_shape(spec(box(side=100, gap=0.17)))
        self.assertRefused(box(side=100, gap=0.18), 0.18)
        worker.build_shape(spec(box(side=1000, gap=0.24)))
        self.assertRefused(box(side=1000, gap=0.26), 0.26)

    def test_the_broken_solid_of_several_is_named(self):
        script = box(gap=1.0) + "result = cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1, cq.Vector(50, 0, 0)), result])\n"
        error = self.assertRefused(script, 1.0)
        self.assertIn("solid[1]", str(error))
        self.assertEqual(error.diagnostic["failures"][0]["entity"]["owners"], [{"solidIndex": 1}])

    def test_a_saved_design_still_displays(self):
        self.assertGreater(worker.build_shape(spec(box(gap=1.0), checking=False)).Volume(), 0)
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "request.json").write_text(json.dumps(spec(box(gap=1.0), checking=False)))
            saved = worker.run(folder / "request.json", folder / "saved", 2, defer_step=True)
            # Its receipt doesn't excuse the same program in a build that checks it.
            (folder / "request.json").write_text(json.dumps(spec(box(gap=1.0))))
            with self.assertRaisesRegex(worker.ModelError, "boundary of solid"):
                worker.run(folder / "request.json", folder / "checked", 2, defer_step=True, validated_hash=saved["validatedHash"])

    def test_a_deferred_build_reports_the_gap_at_once(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "request.json").write_text(json.dumps(spec(box(gap=1.0))))
            with self.assertRaisesRegex(worker.ModelError, "boundary of solid"):
                worker.run(folder / "request.json", folder / "output", 2, defer_step=True, verify_later=True)

    def test_designs_may_be_as_loose_as_their_imported_parts(self):
        namespace = {"cq": cq}
        exec(box(gap=1.0, tolerance=1.5), namespace)
        asset = {"id": "loose", "name": "loose.brep", "format": "brep", "path": "input-000.brep"}
        with tempfile.TemporaryDirectory() as directory:
            worker.write_brep(namespace["result"], Path(directory) / asset["path"])
            def build(script, **fields):
                return worker.build_shape(spec(script, inputAssets=[asset], **fields), asset_directory=directory)
            build("result = imported_assets['loose']", validateInputs=True)
            drill = "part = imported_assets['loose'].cut(cq.Solid.makeCylinder(2, 60, cq.Vector(10, 10, -20)))\n"
            self.assertEqual(len(build(drill + "result = part").Faces()), 7)
            build(drill + "result = part.scale(25.4)")
            build(drill + "result = cq.Assembly(part).add(cq.Solid.makeBox(5, 5, 5), loc=cq.Location((90, 0, 0)))")
            # A fault much greater than the part's own is the program's.
            with self.assertRaisesRegex(worker.ModelError, "boundary of solid"):
                build(box(side=30, gap=4, tolerance=5))


if __name__ == "__main__":
    unittest.main()
