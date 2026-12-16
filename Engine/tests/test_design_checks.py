"""`lad.checking` runs a program's design checks while a design is made and skips them when it is displayed."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

# A plate whose slot must stay open: the check intersects the slot's passage
# with the plate, as a program guarding its design intent would.
PLATE = """
plate = cq.Workplane("XY").box(40, 20, 6).val()
passage = cq.Solid.makeBox(4, 30, 10, cq.Vector(-2, -15, -5))
plate = plate.cut(passage{blocked})
if lad.checking and plate.intersect(passage).Volume() > 1e-6:
    raise ValueError("The slot passage is blocked")
result = plate
"""
OPEN = PLATE.format(blocked="")
BLOCKED = PLATE.format(blocked=".translate((0, 0, 20))")


def spec(script, checking=False):
    value = {"title": "Plate", "summary": "Design check test.", "units": "mm", "script": script}
    if checking:
        value["checking"] = True
    return value


class DesignCheckTests(unittest.TestCase):
    def test_checks_run_only_in_checking_builds(self):
        with self.assertRaisesRegex(worker.ModelError, "The slot passage is blocked"):
            worker.build_shape(spec(BLOCKED, checking=True))
        displayed = worker.build_shape(spec(BLOCKED))
        self.assertGreater(displayed.Volume(), 0, "Displaying a saved design skips its checks")

    def test_passing_checks_construct_the_displayed_geometry(self):
        checked, displayed = worker.build_shape(spec(OPEN, checking=True)), worker.build_shape(spec(OPEN))
        self.assertEqual(checked.Volume(), displayed.Volume())
        self.assertEqual(len(checked.Faces()), len(displayed.Faces()))

    def test_checking_and_displaying_builds_earn_one_receipt(self):
        import cadquery as cq
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(worker.validation_hash(spec(OPEN, checking=True), Path(directory), cq),
                             worker.validation_hash(spec(OPEN), Path(directory), cq))

    def test_the_build_option_is_true_when_present(self):
        with self.assertRaisesRegex(worker.ModelError, "design checking build option must be true"):
            worker.validate_spec({**spec(OPEN), "checking": False})

    def test_a_checking_build_request_runs_the_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "request.json").write_text(json.dumps(spec(BLOCKED, checking=True)))
            with self.assertRaisesRegex(worker.ModelError, "The slot passage is blocked"):
                worker.run(folder / "request.json", folder / "output", 2, defer_step=True)
            (folder / "request.json").write_text(json.dumps(spec(BLOCKED)))
            preview = worker.run(folder / "request.json", folder / "displayed", 2, defer_step=True)
            self.assertEqual(preview["solids"], 1)


if __name__ == "__main__":
    unittest.main()
