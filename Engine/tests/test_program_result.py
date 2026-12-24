"""What a design program may assign to `result`, and what its author learns when it isn't right."""
import json
import math
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

import cadquery as cq

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

# Two cubes that share a face, as one native shape.
JOINED = """
from OCP.BOPAlgo import BOPAlgo_Builder
from OCP.BRep import BRep_Builder
from OCP.TopoDS import TopoDS_CompSolid
def fused(*shapes):
    builder = BOPAlgo_Builder()
    for shape in shapes:
        builder.AddArgument(shape.wrapped)
    builder.Perform()
    return cq.Shape.cast(builder.Shape())
cubes = fused(cq.Solid.makeBox(10, 10, 10), cq.Solid.makeBox(10, 10, 10).translate((10, 0, 0)))
joined = TopoDS_CompSolid()
BRep_Builder().MakeCompSolid(joined)
for cube in cubes:
    BRep_Builder().Add(joined, cube.wrapped)
"""


class ProgramResultTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def build(self, script, checking=True, inputs=None, **options):
        """Build a design as the app does, by default with its exact checks and STEP verification."""
        folder = Path(tempfile.mkdtemp(dir=self.folder))
        spec = {"title": "Result", "summary": "A result", "units": "mm", "script": script}
        if checking:
            spec["checking"] = True
        if inputs:
            spec["inputAssets"] = [{"id": name, "name": name, "format": "brep", "path": f"input-{index:03}.brep"}
                                   for index, name in enumerate(inputs)]
            for asset, shape in zip(spec["inputAssets"], inputs.values()):
                worker.write_brep(shape, folder / asset["path"])
        (folder / "request.json").write_text(json.dumps(spec))
        return worker.run(folder / "request.json", folder / "output", 2, defer_step=True, **options)

    def refusal(self, script, **options):
        with self.assertRaises(worker.ModelError) as caught:
            self.build(script, **options)
        self.assertEqual(worker.failure_kind(caught.exception), "design")
        return caught.exception

    def names(self, parts):
        return [(part["name"], part["solidIndices"], self.names(part["children"] or [])) for part in parts]

    def test_solids_that_share_faces_are_separate_parts(self):
        cubes = self.build(JOINED + "result = cubes")
        for result in ("joined", "cq.Workplane(cq.Shape.cast(joined))", "cq.Compound.makeCompound([cq.Shape.cast(joined)])"):
            with self.subTest(result=result):
                design = self.build(JOINED + f"result = {result}")
                self.assertEqual(self.names(design["parts"]), [("Part 1", [0], []), ("Part 2", [1], [])])
                self.assertAlmostEqual(design["volume"], 2000, places=9)
                self.assertAlmostEqual(design["area"], 1200, places=9)
                self.assertEqual(design["bounds"], [0, 0, 0, 20, 10, 10])
                self.assertEqual(design["topology"], cubes["topology"])

    def test_an_assembly_part_can_be_solids_that_share_faces(self):
        design = self.build(JOINED + """
result = cq.Assembly().add(cq.Shape.cast(joined), name='Block', loc=cq.Location((0, 0, 5)))
result.add(cq.Solid.makeBox(3, 3, 3), name='Foot')
""")
        self.assertEqual(self.names(design["parts"]),
                         [("Block", [], [("Part 1", [0], []), ("Part 2", [1], [])]), ("Foot", [2], [])])
        self.assertAlmostEqual(design["volume"], 2027, places=9)

    def test_solids_that_share_a_face_touch_without_overlapping(self):
        design = self.build(JOINED + "result = joined")
        shutil.copy(design["brepPath"], self.folder / "source.brep")
        request = {"operation": "clearance", "brepAsset": "source.brep", "validatedNative": True,
                   "pairs": [[[0], [1]]], "poses": [[]]}
        contact = worker.clearance_brep(request, self.folder, cq, 2)["samples"][0][0]
        self.assertEqual((contact["distance"], contact["overlapVolume"]), (0, 0))

    def test_an_imported_file_can_hold_solids_that_share_faces(self):
        namespace = {"cq": cq}
        exec(JOINED, namespace)
        design = self.build("result = imported_assets['joined']", inputs={"joined": cq.Shape.cast(namespace["joined"])})
        self.assertEqual(design["solids"], 2)
        self.assertAlmostEqual(design["volume"], 2000, places=9)

    def test_an_operation_that_leaves_nothing_says_so(self):
        cube, larger = "cq.Workplane().box(5, 5, 5)", "cq.Workplane().box(9, 9, 9)"
        for result in (f"{cube}.cut({larger})", f"{cube}.val().cut({larger}.val())",
                       f"{cube}.intersect({cube}.translate((50, 0, 0)))",
                       "cq.Compound.makeCompound([])", "cq.Compound.makeCompound([cq.Compound.makeCompound([])])"):
            with self.subTest(result=result):
                message = str(self.refusal(f"result = {result}"))
                self.assertIn("Python design result contains no solid: the operation that made it produced none.", message)
                self.assertNotIn("construction", message)

    def test_a_value_that_cannot_hold_a_design_is_named(self):
        for result, reason in (
                ("None", "not None."), ("[cq.Solid.makeBox(1, 1, 1)]", "not list. Put several parts in an Assembly."),
                ("cq.Sketch().rect(3, 4)", "not Sketch."),
                ("cq.Workplane()", "holds nothing instead of solids."),
                ("cq.Workplane().box(1, 1, 1).faces('>Z').workplane()", "holds nothing instead of solids."),
                ("cq.Workplane().pushPoints([(1, 2), (3, 4)])", "holds Vector instead of solids."),
                ("cq.Assembly()", "an Assembly without parts."),
                ("cq.Assembly().add(cq.Assembly(name='A')).add(cq.Assembly(name='B'))", "an Assembly without parts."),
                ("__import__('OCP.TopoDS').TopoDS.TopoDS_Solid()", "a null shape: the operation that made it failed.")):
            with self.subTest(result=result):
                message = str(self.refusal(f"result = {result}"))
                self.assertTrue(message.startswith("Python design result "), message)
                self.assertIn(reason, message)

    def test_construction_geometry_is_still_refused_as_such(self):
        for result in ("cq.Workplane().circle(4)", "cq.Solid.makeBox(1, 2, 3).Shells()[0]",
                       "cq.Solid.makeBox(5, 5, 5).intersect(cq.Face.makePlane(3, 3, (2, 2, 2)))",
                       "cq.Compound.makeCompound([cq.Solid.makeBox(1, 2, 3), cq.Edge.makeLine((0, 0, 0), (0, 0, 9))])"):
            with self.subTest(result=result):
                self.assertIn("must contain only closed solids; remove construction wires, faces and tools",
                              str(self.refusal(f"result = {result}")))

    def test_an_empty_group_beside_real_parts_is_harmless(self):
        box, nothing = "cq.Solid.makeBox(1, 2, 3)", "cq.Assembly(name='Later')"
        for result, parts in (
                (f"cq.Assembly().add({nothing}).add({box}, name='Box')", [("Box", [0], [])]),
                (f"cq.Assembly().add({box}, name='Box').add({nothing})", [("Box", [0], [])]),
                (f"cq.Assembly().add(cq.Assembly(name='Case').add({nothing}).add({box}, name='Lid'))",
                 [("Case", [], [("Lid", [0], [])])]),
                (f"cq.Compound.makeCompound([cq.Compound.makeCompound([]), {box}])", [("Part 1", [0], [])]),
                (f"cq.Compound.makeCompound([{box}, cq.Compound.makeCompound([cq.Compound.makeCompound([])])])",
                 [("Part 1", [0], [])])):
            with self.subTest(result=result):
                design = self.build(f"result = {result}")
                self.assertEqual(self.names(design["parts"]), parts)
                self.assertAlmostEqual(design["volume"], 6, places=12)
                self.assertAlmostEqual(design["area"], 22, places=12)

    def test_an_empty_group_keeps_the_names_of_the_parts_beside_it(self):
        design = self.build("""
base = cq.Solid.makeBox(1, 2, 3)
lid = base.translate((5, 0, 0))
result = cq.Compound.makeCompound([base.cut(cq.Solid.makeBox(9, 9, 9)), base, lid])
""")
        self.assertEqual(self.names(design["parts"]), [("Base", [0], []), ("Lid", [1], [])])

    def test_an_assembly_part_that_went_missing_is_named(self):
        add = "result = cq.Assembly().add(cq.Assembly(name='Case').add({}, name='Lid')).add(cq.Solid.makeBox(1, 1, 1), name='Base')"
        for part, reason in (("cq.Solid.makeBox(1, 1, 1).cut(cq.Solid.makeBox(2, 2, 2))", "contains no solid"),
                             ("cq.Workplane().box(1, 1, 1).faces('>Z').workplane()", "is a Workplane that holds nothing"),
                             ("cq.Workplane().circle(3)", "must contain only closed solids"),
                             ("[cq.Solid.makeBox(1, 1, 1)]", "must be a CadQuery Shape or Workplane, not list.")):
            with self.subTest(part=part):
                self.assertIn(f"Assembly part 'Lid' {reason}", str(self.refusal(add.format(part))))
        self.assertTrue(str(self.refusal(add.format("cq.Compound.makeCompound([])").replace(", name='Lid'", "")))
                        .startswith("An Assembly part without a name contains no solid"))

    def test_a_solid_without_faces_is_refused_as_such(self):
        hollow = """
from OCP.BRep import BRep_Builder
from OCP.TopoDS import TopoDS_Solid
empty = TopoDS_Solid()
BRep_Builder().MakeSolid(empty)
"""
        self.assertIn("solid[0] has no faces", str(self.refusal(hollow + "result = empty")))
        self.assertIn("solid[1] has no faces", str(self.refusal(
            hollow + "result = cq.Compound.makeCompound([cq.Solid.makeBox(1, 2, 3), cq.Shape.cast(empty)])")))


if __name__ == "__main__":
    unittest.main()
