"""Valid designs whose surfaces a STEP reader misplaces are written so that they read back exactly."""
import json
import math
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock

import cadquery as cq
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from test_step_colors import read_xde_parts

CUP = "result = cq.Workplane().circle({0}).extrude(30).faces('<Z').edges().fillet({1}).faces('>Z').shell(-{2})"
BEND = """import math
turn = math.radians({0})
path = cq.Workplane('XZ').polyline([(0, 0), (0, 40), (40 * math.sin(turn), 40 + 40 * math.cos(turn))])
result = cq.Workplane().circle(5).sweep(path, transition='round')"""
OUTLINE = """import math
points = [((20 + 3 * math.sin(2.3 * i)) * math.cos(2 * math.pi * i / 7),
           (20 + 3 * math.sin(2.3 * i)) * math.sin(2 * math.pi * i / 7)) for i in range(7)]
def outline():
    return cq.Workplane().spline(points, periodic=True).close()
"""
WALL = OUTLINE + "result = outline().offset2D(2).extrude(10).cut(outline().extrude(10))"
# The shell of this vase has an offset surface too, but its file reads back right.
VASE = ("result = (cq.Workplane('XZ').lineTo(20, 0).spline([(26, 15), (14, 35), (22, 50)], includeCurrent=True)"
        ".lineTo(0, 50).close().revolve(360, (0, 0, 0), (0, 1, 0)).faces('>Z').shell(-1.5))")
BALL_CUT = "result = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().sphere(10){0}.translate((14, 20, 0)))"


def cup_volume(radius, fillet, wall):
    def rounded(radius, height, fillet):
        # Pappus: the bottom corner loses a square less a quarter disc.
        square = fillet ** 2 * (radius - fillet / 2)
        quarter = (radius - fillet) * math.pi * fillet ** 2 / 4 + fillet ** 3 / 3
        return math.pi * radius ** 2 * height - 2 * math.pi * (square - quarter)
    return rounded(radius, 30, fillet) - rounded(radius - wall, 30 - wall, fillet - wall)


def bend_volume(degrees):
    # Two cylinders that meet in the bend's miter on the inside, and a sector of a ball on the outside.
    turn = math.radians(degrees)
    return 2 * math.pi * 25 * 40 + 2 / 3 * 125 * (turn - 2 * math.tan(turn / 2))


def wall_volume():
    scope = {"cq": cq}
    exec(OUTLINE, scope)
    # A curve and its parallel at distance d enclose length * d + pi * d².
    return 10 * (scope["outline"]().val().Length() * 2 + math.pi * 4)


CASES = {"wide cup": (CUP.format(20, 10, 2), cup_volume(20, 10, 2)),
         "small cup": (CUP.format(10, 5, 1), cup_volume(10, 5, 1)),
         "45° bend": (BEND.format(45), bend_volume(45)),
         "60° bend": (BEND.format(60), bend_volume(60)),
         "90° bend": (BEND.format(90), bend_volume(90)),
         "wall around a spline": (WALL, wall_volume())}


def holed_ball_volume(radius, cut, middle, a, b):
    """A ball cut flat `cut` below its center, less an elliptical hole along Z centered at x = `middle`."""
    height = radius + cut
    # The hole takes the ball's height above the flat, integrated over its outline.
    nodes, weights = np.polynomial.legendre.leggauss(40)
    reach, angles = (nodes + 1) / 2, np.arange(256) * 2 * math.pi / 256
    x, y = middle + a * np.outer(reach, np.cos(angles)), b * np.outer(reach, np.sin(angles))
    heights = np.sqrt(radius ** 2 - x ** 2 - y ** 2) + cut
    return (math.pi * height ** 2 * (3 * radius - height) / 3
            - a * b * 2 * math.pi / 256 * (weights / 2 * reach) @ heights.sum(axis=1))


def solid(script):
    return worker.build_shape({"title": "Part", "summary": "STEP test.", "units": "mm", "script": script}, 2).Solids()[0]


def volume(shape):
    return worker._shape_measurements(shape, volume=True)[0]


def surfaces(shape):
    return {face.geomType() for face in shape.Faces()}


class StepCopyTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def run_worker(self, request, brep=None, **options):
        folder = Path(tempfile.mkdtemp(dir=self.folder))
        if brep is not None:
            shutil.copyfile(brep, folder / "source.brep")
        (folder / "request.json").write_text(json.dumps(request))
        return worker.run(folder / "request.json", folder / "output", 2, **options), folder / "output"

    def build(self, script, **options):
        return self.run_worker({"title": "Part", "summary": "STEP test.", "units": "mm", "script": script}, **options)

    def assert_file_holds(self, path, volumes):
        """The file's solids pass every check of an import and have these volumes."""
        solids = worker.import_step(path, cq).Solids()
        self.assertEqual(len(solids), len(volumes))
        for actual, expected in zip(sorted(map(volume, solids)), sorted(volumes)):
            self.assertAlmostEqual(actual / expected, 1, delta=1e-6)

    def test_designs_that_a_plain_file_misplaces_are_accepted_exactly(self):
        for name, (script, expected) in CASES.items():
            with self.subTest(name=name):
                preview, output = self.build(script)
                self.assertAlmostEqual(preview["volume"] / expected, 1, delta=1e-7)
                self.assert_file_holds(output / "model.step", [expected])
                self.assertEqual({path.name for path in output.iterdir() if path.name.startswith(".step")}, set())

    def test_a_hole_that_touches_the_edge_of_its_face_reads_back(self):
        # The file's readers tell the two outlines' common vertex apart, and
        # then take the outlines for crossing.
        for gap in (1e-7, 0, -1e-9, -1e-7):
            with self.subTest(gap=gap):
                preview, output = self.build(f"""ball = cq.Workplane().sphere(20).cut(
    cq.Workplane().box(80, 80, 80).translate((0, 0, -56)))
result = ball.cut(cq.Workplane().center(9 + {gap}, 0).ellipse(3, 4).extrude(100, both=True))""")
                expected = holed_ball_volume(20, 16, 9 + gap, 3, 4)
                self.assertAlmostEqual(preview["volume"] / expected, 1, delta=1e-7)
                self.assert_file_holds(output / "model.step", [expected])
                trusted = worker.import_step(output / "model.step", cq, validate=False)
                self.assertTrue(trusted.isValid(), "Later builds read the same solid without validating it.")

    def test_a_deferred_verification_accepts_them_and_keeps_the_exact_solid(self):
        for name, (script, expected) in CASES.items():
            with self.subTest(name=name):
                preview, _ = self.build(script, defer_step=True, verify_later=True)
                brep = Path(preview["brepPath"])
                native = worker._read_brep_file(brep, cq, "test solid")
                self.assertTrue({"OFFSET", "REVOLUTION"} & (surfaces(native) | {edge.geomType() for edge in native.Edges()}),
                                "The design keeps its exact surfaces.")
                parts = [{key: part[key] for key in ("volume", "area", "bounds", "centroid")}
                         for part in preview["topology"]["parts"]]
                verified, _ = self.run_worker({"operation": "verify", "brepAsset": "source.brep", "validatedNative": True,
                                               "expectedParts": parts}, brep=brep, native_only=True)
                self.assertTrue(verified["verified"])

    def test_a_repeated_build_writes_the_same_faithful_file(self):
        script, expected = CASES["wide cup"]
        first, _ = self.build(script, defer_step=True)
        with mock.patch.object(worker, "write_verified_step", side_effect=AssertionError("Verified before")):
            _, output = self.build(script, validated_hash=first["validatedHash"])
        self.assert_file_holds(output / "model.step", [expected])

    def test_every_export_holds_the_same_parts(self):
        block = cq.Solid.makeBox(8, 14, 2).translate((60, 0, 0))
        cup, bend, wall = (solid(CASES[name][0]) for name in ("wide cup", "60° bend", "wall around a spline"))
        solids = [cup, block, bend.rotate((0, 0, 0), (1, 2, 3), 50).translate((0, 90, 5)), wall.translate((-80, 0, 0)),
                  cup.moved(cq.Location((0, -90, 0), (1, 0, 0), 180))]
        volumes = [cup_volume(20, 10, 2), 224, bend_volume(60), wall_volume(), cup_volume(20, 10, 2)]
        brep = self.folder / "parts.brep"
        worker.write_brep(cq.Compound.makeCompound(solids), brep)
        colors = [{"solidIndex": index, "color": {"red": index / 4, "green": 0.5, "blue": 1 - index / 4}} for index in range(5)]
        turn = [1, 0, 0, 7, 0, 0, -1, 100, 0, 1, 0, 30, 0, 0, 0, 1]
        for name, fields, files in (
                ("whole", {}, {"model.step": range(5)}),
                ("selection", {"solidIndices": [1, 2]}, {"model.step": [1, 2]}),
                ("individual parts", {"individualParts": [[3], [0, 1], [2], [4]]},
                 {"part-0000.step": [3], "part-0001.step": [0, 1], "part-0002.step": [2], "part-0003.step": [4]}),
                ("for printing", {"solidTransforms": [{"solid": 0, "matrix": turn}, {"solid": 3, "matrix": turn}],
                                  "solidIndices": [0, 3], "individualParts": [[0], [3]]},
                 {"part-0000.step": [0], "part-0001.step": [3]})):
            with self.subTest(name=name):
                _, output = self.run_worker({"operation": "export", "brepAsset": "source.brep", "solidColors": colors, **fields},
                                            brep=brep)
                for file, indices in files.items():
                    self.assert_file_holds(output / file, [volumes[index] for index in indices])
                    written = [part["color"][0] for part in read_xde_parts(output / file)]
                    self.assertEqual(len(written), len(indices))
                    for actual, index in zip(sorted(written), sorted(indices)):
                        self.assertAlmostEqual(actual, index / 4, places=6)

    def test_only_a_solid_whose_file_reads_back_wrong_is_copied(self):
        cup, vase, block = solid(CASES["wide cup"][0]), solid(VASE), cq.Solid.makeBox(1, 2, 3)
        self.assertIn("OFFSET", surfaces(vase))
        worker.write_step([cup], self.folder / "plain.step", cq)
        before = self.folder / "before.brep"
        worker.write_brep(cup, before)
        written = worker.step_solids([block, cup, vase], self.folder, cq)
        self.assertIs(written[0], block)
        self.assertIs(written[2], vase)
        self.assertIn("OFFSET", surfaces(cup))
        self.assertEqual(surfaces(written[1]), surfaces(cup) - {"OFFSET"} | {"BSPLINE"})
        self.assertAlmostEqual(volume(written[1]) / cup_volume(20, 10, 2), 1, delta=1e-7)
        after = self.folder / "after.brep"
        worker.write_brep(cup, after)
        self.assertEqual(before.read_bytes(), after.read_bytes(), "Writing a copy changes nothing in the design.")

    def test_an_ordinary_design_is_written_and_read_once(self):
        with (mock.patch.object(worker, "write_step", wraps=worker.write_step) as write,
              mock.patch.object(worker, "validate_step_roundtrip", wraps=worker.validate_step_roundtrip) as verify):
            self.build(VASE)
        self.assertEqual((write.call_count, verify.call_count), (1, 1))

    def test_instances_share_one_check(self):
        cup = solid(CASES["wide cup"][0])
        instances = [cup.moved(cq.Location((50 * index, 0, 0), (0, 0, 1), 30 * index)) for index in range(4)]
        with mock.patch.object(worker, "validate_step_roundtrip", wraps=worker.validate_step_roundtrip) as verify:
            written = worker.step_solids(instances, self.folder, cq)
        self.assertEqual(verify.call_count, 2, "The solid as it is, then its copy.")
        for copy, instance in zip(written, instances):
            self.assertTrue(copy.wrapped.IsPartner(written[0].wrapped))
            self.assertFalse(copy.wrapped.IsPartner(cup.wrapped))
            for actual, expected in zip(worker.exact_bounds(copy), worker.exact_bounds(instance)):
                self.assertAlmostEqual(actual, expected, places=4)

    def test_a_design_no_copy_can_save_names_its_face(self):
        with self.assertRaisesRegex(worker.ModelError, "failed STEP verification") as caught:
            self.build(BALL_CUT.format(""))
        message, faces = str(caught.exception), caught.exception.diagnostic["designFaces"]
        self.assertEqual(len(faces), 1)
        native = solid(BALL_CUT.format("")).Faces()[faces[0]["entity"]["localIndex"]]
        self.assertEqual(native.geomType(), "SPHERE")
        self.assertIn(f"solid[0]/face[{faces[0]['entity']['localIndex']}] (sphere); bounds (mm): [", message)
        self.assertIn("quarter turn", message)
        # The advice works: only the ball's axis and seam turn, not its shape.
        for axis in ((1, 0, 0), (0, 1, 0), (0, 0, 1)):
            with self.subTest(axis=axis):
                self.build(BALL_CUT.format(f".rotate((0, 0, 0), {axis}, 90)"))

    def test_a_lossy_file_is_still_refused(self):
        original = worker.write_step

        def moved(solids, path, cq, colors=None, indices=None, names=None):
            return original([solid.translate((5, 0, 0)) for solid in solids], path, cq, colors=colors, indices=indices)

        for name in ("wide cup", "60° bend"):
            with self.subTest(name=name), mock.patch.object(worker, "write_step", side_effect=moved):
                with self.assertRaisesRegex(worker.ModelError, "STEP verification"):
                    self.build(CASES[name][0], defer_step=True)


if __name__ == "__main__":
    unittest.main()
