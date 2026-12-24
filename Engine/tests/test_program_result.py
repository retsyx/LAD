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

# A sheet that lies inside a cube.
LOOSE = JOINED + """
cube = cq.Solid.makeBox(20, 20, 20)
sheet = cq.Face.makePlane(5, 5, (10, 10, 10))
def divided(*shapes):
    return fused(*shapes).Solids()[0]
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

    def refused_faces(self, script):
        error = self.refusal(LOOSE + script, verify_later=True)
        self.assertEqual(error.diagnostic["stage"], "native_validation")
        self.assertEqual({failure["status"] for failure in error.diagnostic["failures"]}, {"LooseFace"})
        return str(error), error.diagnostic["failures"]

    def test_a_face_left_inside_a_solid_is_named_before_the_design_displays(self):
        for script, where in (
                ("result = divided(cube, sheet)", [7.5, 7.5, 10, 12.5, 12.5, 10]),
                ("result = cube.split(sheet)", [7.5, 7.5, 10, 12.5, 12.5, 10]),
                ("result = cq.Workplane(cube).split(cq.Workplane(sheet))", [7.5, 7.5, 10, 12.5, 12.5, 10]),
                # Half inside: it ends at a face of the solid.
                ("result = divided(cube, sheet.translate((-10, 0, 0)))", [0, 7.5, 10, 2.5, 12.5, 10]),
                ("result = divided(cube, cq.Solid.makeCylinder(3, 6, (10, 10, 5)).faces('%CYLINDER'))", [7, 7, 5, 13, 13, 11])):
            with self.subTest(script=script):
                message, failures = self.refused_faces(script)
                self.assertIn("solid[0] has a face inside that bounds nothing: face[6]", message)
                self.assertEqual(len(failures), 1)
                self.assertEqual(failures[0]["entity"], {"kind": "face", "index": 6, "owners": [{"solidIndex": 0, "localIndex": 6}]})
                for value, expected in zip(failures[0]["bounds"], where, strict=True):
                    self.assertAlmostEqual(value, expected, places=6)

    def test_a_loose_face_names_the_solid_it_is_in(self):
        message, failures = self.refused_faces("""
result = cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1).translate((-9, 0, 0)), divided(cube, sheet, sheet.translate((0, 0, 3)))])
""")
        self.assertIn("solid[1] has 2 faces inside that bound nothing: face[6]", message)
        self.assertEqual([failure["entity"]["index"] for failure in failures], [12, 13])

    def test_the_suggested_ways_out_of_a_loose_face_work(self):
        without = self.build(LOOSE + "result = cq.Solid.makeSolid(cube.split(sheet).outerShell())")
        self.assertEqual((without["solids"], without["faces"]), (1, 6))
        self.assertAlmostEqual(without["area"], 2400, places=8)
        halves = self.build(LOOSE + "result = cube.split(cq.Face.makePlane(50, 50, (10, 10, 10)))")
        self.assertEqual(halves["solids"], 2)
        self.assertAlmostEqual(halves["volume"], 8000, places=8)

    def test_a_loose_face_too_small_for_step_verification_does_no_harm(self):
        design = self.build(LOOSE + "result = divided(cube, cq.Face.makePlane(0.05, 0.05, (10, 10, 10)))")
        self.assertEqual(design["faces"], 7)

    def test_a_saved_design_is_not_checked_for_loose_faces(self):
        self.build(LOOSE + "result = divided(cube, sheet)", checking=False, verify_later=True)

    def test_loose_edges_and_vertices_do_no_harm(self):
        for script in ("result = divided(cube, cq.Edge.makeLine((5, 5, 5), (9, 9, 9)))",
                       "result = divided(cube, cq.Edge.makeCircle(3, (10, 10, 10)))",
                       "result = divided(cube, cq.Vertex.makeVertex(5, 5, 5))",
                       "result = divided(cube, cq.Vertex.makeVertex(5, 5, 20))",
                       "result = divided(cube, cq.Vertex.makeVertex(5, 0, 20))"):
            with self.subTest(script=script):
                design = self.build(LOOSE + script)
                self.assertEqual((design["solids"], design["faces"]), (1, 6))
                self.assertAlmostEqual(design["volume"], 8000, places=8)
                self.assertAlmostEqual(design["area"], 2400, places=8)

    def test_outlines_drawn_on_a_face_divide_it(self):
        for script, faces in (("result = cube.split(cq.Edge.makeCircle(3, (10, 10, 20)))", 7),
                              ("result = cube.split(cq.Edge.makeLine((0, 5, 20), (20, 9, 20)))", 7),
                              ("result = cq.Solid.makeCylinder(5, 20).split(cq.Edge.makeCircle(5, (0, 0, 10)))", 4)):
            with self.subTest(script=script):
                self.assertEqual(self.build(LOOSE + script)["faces"], faces)

    def test_an_edge_that_ends_on_a_face_is_not_called_a_missing_wall(self):
        for script, where in (("cube.split(cq.Edge.makeLine((5, 5, 20), (9, 9, 20)))", "[7, 7, 20]"),
                              ("cube.split(cq.Edge.makeLine((0, 5, 20), (9, 9, 20)))", "[4.5, 7, 20]"),
                              ("cq.Solid.makeCylinder(5, 20).split(cq.Edge.makeLine((0, 5, 5), (0, 5, 15)))", "[0, 5, 10]")):
            with self.subTest(script=script):
                message = str(self.refusal(LOOSE + f"result = {script}"))
                self.assertIn(f"An edge lies on a face near {where} mm without dividing it", message)
                self.assertNotIn("wall", message)


if __name__ == "__main__":
    unittest.main()
