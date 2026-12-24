"""The long-lived native worker serves only native operations and reuses solids."""
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from OCP.BRepTools import BRepTools
from OCP.TopTools import TopTools_FormatVersion

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

ROOT = Path(__file__).resolve().parents[2]


def stage(folder, name, payload):
    directory = folder / name
    directory.mkdir()
    (directory / "request.json").write_text(json.dumps(payload))
    return directory


class NativeServingTests(unittest.TestCase):
    def test_serving_answers_native_requests_and_refuses_programs(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            runtime = stage(folder, "runtime", {"operation": "runtime"})
            program = stage(folder, "program", {"title": "Box", "summary": "Generated program", "units": "mm",
                                                "script": "result = cq.Solid.makeBox(1, 1, 1)"})
            mesh = stage(folder, "mesh", {"operation": "mesh_inspect"})
            lines = "".join(json.dumps({"id": index, "request": str(directory / "request.json"),
                                        "output": str(directory), "threads": 1}) + "\n"
                            for index, directory in enumerate([runtime, program, mesh], start=1))
            completed = subprocess.run([sys.executable, str(ROOT / "Engine" / "worker.py"), "--serve"], input=lines,
                                       capture_output=True, text=True, timeout=120)
            self.assertEqual(completed.returncode, 0)
            replies = [json.loads(line) for line in completed.stdout.splitlines()]
            self.assertEqual([reply["id"] for reply in replies], [1, 2, 3])
            self.assertEqual(replies[0]["status"], "complete")
            self.assertIn("runtime", json.loads((runtime / "result.json").read_text()))
            for reply, directory in zip(replies[1:], [program, mesh]):
                self.assertEqual(reply["status"], "error")
                self.assertIn("only native geometry operations", reply["message"])
                self.assertTrue((directory / "error.json").exists())
                self.assertFalse((directory / "result.json").exists(), "A refused request publishes no result.")

    def test_serving_reuses_a_solid_by_identity_and_trusts_validated_solids(self):
        import cadquery as cq
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            source = folder / "source.brep"
            worker.write_brep(cq.Workplane().box(2, 3, 4).val(), source)
            spec = {"brepAsset": "source.brep", "nativeIdentity": "/session/build/model.brep", "validatedNative": True}
            with mock.patch.object(worker, "_serving", True), mock.patch.dict(worker._native_shapes, clear=True), \
                    mock.patch.object(worker, "validate_shape", side_effect=AssertionError("validated solids are not rechecked")):
                first = worker.read_brep(spec, folder, cq, 1)
                source.unlink()
                self.assertIs(worker.read_brep(spec, folder, cq, 1), first, "A repeated identity reuses the parsed solid.")
            # Without the validated marker, a staged solid is validated again,
            # and one-shot processes never cache.
            worker.write_brep(cq.Workplane().box(2, 3, 4).val(), source)
            with mock.patch.object(worker, "validate_shape", wraps=worker.validate_shape) as validate, \
                    mock.patch.dict(worker._native_shapes, clear=True):
                worker.read_brep({"brepAsset": "source.brep", "nativeIdentity": "/session/other/model.brep"}, folder, cq, 1)
                self.assertEqual(validate.call_count, 1)
                self.assertEqual(worker._native_shapes, {})

    def test_no_request_changes_a_served_solid(self):
        import cadquery as cq
        # A rod that fills its bore, and a slider standing on the block.
        block = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().circle(5).extrude(40, both=True)).val()
        rod = cq.Workplane().circle(5).extrude(30, both=True).val()
        slider = cq.Workplane().box(8, 8, 10).edges("|Z").fillet(2).val().translate((14, 0, 25))

        def at(solid, x=0.0, z=0.0, angle=0.0):
            c, s = math.cos(math.radians(angle)), math.sin(math.radians(angle))
            return {"solid": solid, "matrix": [c, -s, 0, x, s, c, 0, 0, 0, 0, 1, z, 0, 0, 0, 1]}

        turned = [at(1, z=2, angle=20), at(2, z=-1)]
        lifts = [0, 3, -1, 0]
        clearance = {"operation": "clearance", "pairs": [[[0], [1]], [[0], [2]]],
                     "poses": [[at(1, z=lift, angle=10 * index), at(2, x=-0.5 * index, z=lift)] for index, lift in enumerate(lifts)]}
        features = [{"kind": kind, "solidIndex": 0, "localIndex": index} for kind in ("vertex", "edge", "face") for index in range(2)]
        with tempfile.TemporaryDirectory() as root, mock.patch.object(worker, "_serving", True), \
                mock.patch.dict(worker._native_shapes, clear=True):
            folder = Path(root)
            worker.write_brep(cq.Compound.makeCompound([block, rod, slider]), folder / "source.brep")
            source = {"brepAsset": "source.brep", "nativeIdentity": "/session/build/model.brep"}
            served = worker.read_brep(source, folder, cq, 1)

            def written():
                BRepTools.Write_s(served.wrapped, str(folder / "written"), True, True,
                                  TopTools_FormatVersion.TopTools_FormatVersion_VERSION_3)
                return (folder / "written").read_bytes()

            def answer(name, request):
                (folder / "request.json").write_text(json.dumps(source | request))
                return worker.run(folder / "request.json", folder / name, 1, native_only=True)

            # The first export only marks the faces as not checked.
            answer("first export", {"operation": "export"})
            before, samples = written(), []
            for name, request in (
                    ("clearance", clearance), ("clearance again", clearance),
                    ("measuring", {"operation": "measure", "features": features[-2:], "solidIndices": []}),
                    ("measuring moved parts", {"operation": "measure", "features": features, "solidIndices": [0, 1, 2],
                                               "solidTransforms": turned}),
                    ("distance", {"operation": "measure", "features": [], "solidIndices": [0, 2], "solidTransforms": turned}),
                    ("orientations", {"operation": "print_orient"}),
                    ("export", {"operation": "export"}),
                    ("moved export", {"operation": "export", "solidTransforms": turned}),
                    ("drawing", {"operation": "dxf", "feature": {"kind": "face", "solidIndex": 2, "localIndex": 0}})):
                with self.subTest(name):
                    result = answer(name, request)
                    self.assertIs(worker._native_shapes[source["nativeIdentity"]], served)
                    self.assertEqual(written(), before)
                    if request is clearance:
                        samples.append(result["samples"])
        self.assertEqual(samples[0], samples[1])
        # Moving along its bore, the rod always touches it. The slider stands
        # on the block, over it or one millimetre inside.
        footprint = 8 * 8 - (4 - math.pi) * 2 ** 2
        for lift, (sliding, standing) in zip(lifts, samples[0]):
            self.assertAlmostEqual(sliding["distance"], 0)
            self.assertAlmostEqual(sliding["overlapVolume"], 0, places=5)
            self.assertAlmostEqual(standing["distance"], max(lift, 0))
            if lift <= 0:
                self.assertAlmostEqual(standing["overlapVolume"], -lift * footprint, places=5)


if __name__ == "__main__":
    unittest.main()
