import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / ".github/scripts/report_test_run.py"
SWIFT = ["Test Suite 'Selected tests' started at 2026-12-26 12:00:00.000",
         "Test Case '-[LADTests.Example testOne]' started.",
         "Test Case '-[LADTests.Example testOne]' passed (0.001 seconds)."]
COMMAND = '"$RUNTIME_PAYLOAD/expanded/python/bin/python3" -m unittest discover -s Engine/tests -v'


class CIReportTests(unittest.TestCase):
    def report(self, *lines):
        """The report of a failed run with these lines, while a crash report is there."""
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            log, empty = folder / "test.log", folder / "empty.log"
            log.write_text("\n".join([*SWIFT, *lines]) + "\n")
            empty.touch()
            crashes = folder / "Library/Logs/DiagnosticReports"
            crashes.mkdir(parents=True)
            crash = {"exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"}, "usedImages": [{"name": "OCP.so"}],
                     "threads": [{"frames": [{"imageIndex": 0, "symbol": "BRepMesh_Crash"}]}], "faultingThread": 0}
            (crashes / "python3.14.ips").write_text("{}\n" + json.dumps(crash))
            environment = {key: value for key, value in os.environ.items() if key != "GITHUB_STEP_SUMMARY"}
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), "failure", str(log), str(empty), str(empty), str(empty)],
                                    env=environment | {"HOME": str(folder)}, capture_output=True, text=True, timeout=60)
            self.assertEqual((result.returncode, result.stderr), (1, ""))
            return result.stdout

    def test_a_native_crash_of_the_python_tests_is_reported_with_its_frames(self):
        for running in (["test_b (test_x.Tests.test_b) ... "],
                        ["test_b (test_x.Tests.test_b)", "Builds a part. ... "]):
            running[-1] += f"Scripts/test.sh: line 12: 38858 Segmentation fault: 11  {COMMAND}"
            report = self.report("test_a (test_x.Tests.test_a) ... ok", *running)
            self.assertIn("test_b (test_x.Tests.test_b): Segmentation fault: 11", report)
            self.assertIn("OCP.so BRepMesh_Crash", report)
            self.assertNotIn("System log", report)

    def test_a_failed_test_brings_no_crash_report(self):
        report = self.report("agent.sh: line 3: 412 Terminated: 15  sleep 60", "test_a (test_x.Tests.test_a) ... FAIL",
                             "FAIL: test_a (test_x.Tests.test_a)", "Ran 1 test in 0.001s", "FAILED (failures=1)")
        self.assertIn("FAIL: test_a", report)
        self.assertNotIn("Test processes that ended", report)
        self.assertNotIn("Crash report", report)


if __name__ == "__main__":
    unittest.main()
