"""The profiler, which is only run by hand, keeps up with the worker it times."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/profile-worker.py"
BOX = {"title": "Box", "summary": "A box", "units": "mm", "script": "result = cq.Solid.makeBox(2, 3, 4)"}


class ProfileWorkerTests(unittest.TestCase):
    def test_times_the_stages_of_a_staged_build(self):
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            (folder / "request.json").write_text(json.dumps(BOX))
            process = subprocess.run([sys.executable, str(SCRIPT), str(folder)], capture_output=True, text=True, timeout=120)
            self.assertEqual(process.returncode, 0, process.stderr)
            stages = json.loads((folder / "worker-stages.json").read_text())
            for stage in ("cadqueryImport", "build_script", "validate_shape", "make_preview", "write_brep", "workerTotalAfterImport"):
                self.assertIn(stage, stages)
            self.assertEqual(json.loads((folder / "profile-output/result.json").read_text())["solids"], 1)
            self.assertTrue((folder / "worker.pstats").is_file())


if __name__ == "__main__":
    unittest.main()
