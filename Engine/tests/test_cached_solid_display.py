"""A cached build's native solid displays again without replaying its program while its receipt matches."""
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

PROGRAM = """
plate = cq.Workplane("XY").box(40, 20, 6).val().cut(cq.Solid.makeCylinder(1.6, 10, cq.Vector(0, 0, -5)))
pin = cq.Solid.makeCylinder(2, 8, cq.Vector(30, 0, 0))
result = cq.Assembly(name="Kit").add(plate, name="Plate").add(pin, name="Pin")
"""


class CachedSolidDisplayTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def request(self, script, inputs=()):
        """A build request with its inputs staged beside it, as the app stages them."""
        folder = Path(tempfile.mkdtemp(dir=self.folder))
        assets = []
        for index, data in enumerate(inputs):
            name = f"input-{index:03d}.step"
            (folder / name).write_bytes(data)
            assets.append({"id": f"input{index}", "name": "Input.step", "format": "step", "path": name})
        program = {"title": "Kit", "summary": "A plate and a pin", "units": "mm", "script": script}
        if assets:
            program["inputAssets"] = assets
        return folder, program

    def build(self, script, inputs=()):
        folder, program = self.request(script, inputs)
        (folder / "request.json").write_text(json.dumps(program))
        return worker.run(folder / "request.json", folder / "output", 2, defer_step=True)

    def remesh(self, preview, script, inputs=(), **changes):
        folder, program = self.request(script, inputs)
        shutil.copyfile(preview["brepPath"], folder / "source.brep")
        spec = {"operation": "remesh", "brepAsset": "source.brep", "validatedNative": True,
                "program": program, "receipt": preview["validatedHash"], **changes}
        (folder / "request.json").write_text(json.dumps(spec))
        return folder, worker.run(folder / "request.json", folder, 2, native_only=True)

    def test_a_matching_receipt_displays_the_cached_solid_without_its_program(self):
        built = self.build(PROGRAM)
        with (mock.patch.object(worker, "build_script", side_effect=AssertionError("The program ran again")),
              mock.patch.object(worker, "write_step", side_effect=AssertionError("STEP while displaying"))):
            folder, shown = self.remesh(built, PROGRAM)
        self.assertEqual(shown["validatedHash"], built["validatedHash"])
        self.assertNotIn("pendingValidationHash", shown)
        self.assertEqual(shown["brepPath"], str((folder / "model.brep").resolve()))
        self.assertTrue(Path(shown["brepPath"]).is_file())
        self.assertFalse((folder / "source.brep").exists(), "The staged solid becomes the display's own solid.")
        self.assertFalse((folder / "model.step").exists())
        self.assertTrue((folder / "result.json").is_file() and (folder / "mesh.bin").is_file())
        self.assertEqual((shown["solids"], shown["faces"]), (built["solids"], built["faces"]))
        # Measurements of the solid read back from BREP agree to rounding.
        for key in ("volume", "area"):
            self.assertAlmostEqual(shown[key], built[key], delta=1e-12 * built[key], msg=key)
        self.assertEqual(shown["vertices"].shape, built["vertices"].shape)
        self.assertEqual(shown["triangles"].shape, built["triangles"].shape)
        self.assertEqual(len(shown["topology"]["faces"]), len(built["topology"]["faces"]))

    def test_a_receipt_the_program_no_longer_earns_is_refused(self):
        built = self.build(PROGRAM)
        with self.assertRaisesRegex(worker.ModelError, "no longer matches"):
            self.remesh(built, PROGRAM + "\n")
        with mock.patch.object(worker, "VALIDATION_RULES_VERSION", worker.VALIDATION_RULES_VERSION + 1):
            with self.assertRaisesRegex(worker.ModelError, "no longer matches"):
                self.remesh(built, PROGRAM)

    def test_the_receipt_covers_the_programs_staged_inputs(self):
        import cadquery as cq
        exported = self.folder / "input.step"
        cq.exporters.export(cq.Workplane("XY").box(3, 3, 3), str(exported))
        data = exported.read_bytes()
        script = "result = imported_assets['input0'].val() if hasattr(imported_assets['input0'], 'val') " \
                 "else imported_assets['input0']"
        built = self.build(script, inputs=[data])
        _, shown = self.remesh(built, script, inputs=[data])
        self.assertEqual(shown["validatedHash"], built["validatedHash"])
        with self.assertRaisesRegex(worker.ModelError, "no longer matches"):
            self.remesh(built, script, inputs=[data.replace(b"ISO-10303-21;", b"ISO-10303-21; ", 1)])

    def test_only_the_cached_solid_program_and_receipt_are_accepted(self):
        built = self.build(PROGRAM)
        with self.assertRaisesRegex(worker.ModelError, "program and validation receipt"):
            self.remesh(built, PROGRAM, parts=[])
        with self.assertRaisesRegex(worker.ModelError, "program and validation receipt"):
            self.remesh(built, PROGRAM, receipt=None)


if __name__ == "__main__":
    unittest.main()
