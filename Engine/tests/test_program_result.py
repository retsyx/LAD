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


if __name__ == "__main__":
    unittest.main()
