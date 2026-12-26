"""Report a CI test run as GitHub annotations and a job summary.

usage: report_test_run.py OUTCOME TEST_LOG MEMORY_LOG ENGINE_TEST_LOG ENGINE_MEMORY_LOG

The first two logs are of `Scripts/test.sh -v`, the others of the Swift tests it
skipped for want of the CAD engine (run_engine_tests.sh).

A successful run gets one notice with how many tests ran, how many were skipped
and why, and its peak memory use. If a test was skipped for a reason not in
EXPECTED_SKIPS, or the logs show no results, it gets an error instead, and this
script fails. A failed run gets one error listing failed XCTest cases and Python tests,
the tests whose process died, the crash reports, new diagnostic
reports, relevant system log lines from the first of those XCTest cases, unexpectedly
skipped tests, memory samples and the end of the failed tests' output. The
complete system log window goes to the job log. This script then fails too, in
case no step did.
"""
import collections
import glob
import json
import os
import re
import subprocess
import sys
import time

ANSI = re.compile(r"\x1b\[[0-9;]*m")
XCTEST_CASE = re.compile(r"Test Case '-\[(.+?)\]' (started|passed|failed|skipped)")
XCTEST_PROCESS = re.compile(r"Test Suite 'Selected tests' started at (\S+ [\d:]+)")
XCTEST_SUMMARY = re.compile(r"^(?:Test Suite '|\t Executed \d|$)")
XCTEST_SKIP = re.compile(r"-\[(.+?)\] : Test skipped\W*(.*)$")
# A parallel run gives each test a process of its own and names the test when that process dies.
XCTEST_EXIT = re.compile(r"^error: Process '\S*/xctest -XCTest (\S+) .*' (exited with .*)$")
# How the shell says that a signal ended a command of a test script, such as the
# Python tests. It can follow the name of the running test on the same line.
SHELL_SIGNAL = re.compile(r"(?:Scripts/test|scripts/run_engine_tests)\.sh: line \d+:\s+\d+ (\D+: \d+)\s+(.+)$")
PYTHON_FAILURE = re.compile(r"^(?:FAIL|ERROR): \w+ \(")
PYTHON_TEST = re.compile(r"^(\w+ \([\w.]+\))")
PYTHON_SKIP = re.compile(r"\bskipped (['\"])(.*)\1$")
PYTHON_COUNT = re.compile(r"^Ran (\d+) tests? in ")
PYTHON_SKIP_COUNT = re.compile(r"^(?:OK|FAILED) \(.*\bskipped=(\d+)")
VARIABLE = re.compile(r"\bLAD_\w+")
# Why a test may be skipped here: the variables to set for it, if the reason
# names any, and otherwise the reason. CI runs all other tests, so a skip for
# want of the CAD engine or the sandbox, or for an unknown variable, is an error.
EXPECTED_SKIPS = {
    "for a file or measurement asked for by hand": re.compile(
        r"^(?:LAD_ASSEMBLY_GRAB_PROFILE_PREVIEW|LAD_AUTOSAVE_PROFILE_SOURCE|LAD_EDGE_OCCLUSION_PREVIEW"
        r"|LAD_GPU_MEMORY_PROFILE|LAD_MESH_HOLDER_STL|LAD_PACKAGE_PROFILE_SOURCE|LAD_PACKAGE_ROUNDTRIP_SOURCE"
        r"|LAD_PROFILE_PROJECT|LAD_SURFACE_NORMALS_PREVIEW|LAD_TEST_NATIVE_STEP|LAD_TRANSLUCENCY_PREVIEW"
        r"|LAD_VIEWPORT_PICKING_PROBES|LAD_VIEWPORT_PROFILE_PREVIEW)$|migrate-projects\.sh"),
    "for a signed-in agent": re.compile(r"^LAD_RUN_CODEX_(?:AGENT_)?TESTS$"),
    "for the display or foreground app": re.compile(
        r"window server|awake display|foreground application|Another application's window|\bMetal\b|needs a window"
        r"|save panel", re.IGNORECASE),
    "for this version or setup of macOS": re.compile(
        r"unprivileged test process|require macOS|upper from lower case|clipboard|can't make a .* volume|fills the menu"),
    "which other tests start": re.compile(r"Runs in the process the other tests end"),
}
SAMPLE_FIELD = re.compile(r"(\w+)=(-?\d+)")
CRASH_REPORTS = os.path.expanduser("~/Library/Logs/DiagnosticReports")
CRASH_FRAMES = 30
MEMORY_LINES = 12
SYSTEM_LOG_BEFORE = 5
SYSTEM_LOG_AFTER = 60
SYSTEM_LOG_LINES = 40
SYSTEM_LOG_PREDICATE = ('process == "kernel" OR process == "launchd" OR process == "runningboardd" '
                        'OR process == "WindowServer" OR eventMessage CONTAINS "xctest" '
                        'OR (process == "xctest" AND (messageType == error OR messageType == fault))')
SYSTEM_LOG_KEYWORDS = re.compile(r"\b(kill|terminat|signal|sigkill|sigterm|jetsam|memorystatus|gpu|hang|timeout"
                                 r"|abort|crash|exit|resource)", re.IGNORECASE)
SKIP_LINES = 30
FAILED_OUTPUTS = 8
TAIL_LINES = 40
LINE_LIMIT = 300


def annotate(level, title, text):
    escaped = text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print(f"::{level} title={title}::{escaped}")
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as output:
            output.write(f"## {title}\n\n```\n{text}\n```\n")


def read_lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as log:
            return [ANSI.sub("", line.rstrip("\r\n")) for line in log]
    except OSError:
        return []


def memory_peaks(samples):
    values = [dict((key, int(value)) for key, value in SAMPLE_FIELD.findall(line)) for line in samples]
    values = [value for value in values if value]
    if not values:
        return "No memory samples."
    def most(key):
        return max(value.get(key, 0) for value in values)
    def least(key):
        return min(value.get(key, 0) for value in values)
    return (f"Peak xctest {most('xctest_mb')} MB, Python {most('python_mb')} MB, "
            f"compressor {most('compressor_mb')} MB, swap {most('swap_used_mb')} MB; "
            f"lowest free memory {least('free_pct')}%, disk {least('disk_free_mb')} MB "
            f"({len(values)} samples)")


class TestResults:
    """What became of each test, by its name: why it was skipped, or None if it
    ran. The engine tests that the first log shows as skipped run in the next."""

    def __init__(self):
        self.swift, self.python_skips, self.python_count = {}, {}, 0
        self.failed, self.ended, self.signals, self.failed_output = [], {}, {}, []

    def read(self, lines):
        # Each test process prints its test's output after the test's result.
        output, outputs, unfinished, exits = [], {}, [], {}
        reasons, python_test, python_skips, python_failed = {}, "", {}, False
        for line in lines:
            if XCTEST_PROCESS.search(line):
                output = []
            output.append(line)
            if match := XCTEST_CASE.search(line):
                name, state = match.groups()
                if state == "started":
                    outputs[name] = output
                    unfinished.append(name)
                    continue
                if name in unfinished:
                    unfinished.remove(name)
                self.swift[name] = reasons.get(name, "No reason was found.") if state == "skipped" else None
                if state == "failed" and name not in self.failed:
                    self.failed.append(name)
                    self.failed_output.append(output)
            elif match := XCTEST_SKIP.search(line):
                reasons[match[1]] = match[2]
            elif match := XCTEST_EXIT.match(line):
                exits[match[1].replace("/", " ")] = match[2]
            elif PYTHON_FAILURE.match(line):
                self.failed.append(line)
                if not python_failed:
                    python_failed, output = True, [line]
                    self.failed_output.append(output)
            elif match := PYTHON_COUNT.match(line):
                self.python_count += int(match[1])
            elif match := PYTHON_SKIP_COUNT.match(line):
                if (unexplained := int(match[1]) - len(python_skips)) > 0:
                    python_skips["Python tests"] = f"{unexplained} skipped without a reason found."
            else:
                if match := PYTHON_TEST.match(line):
                    python_test = match[1]
                if match := PYTHON_SKIP.search(line):
                    python_skips[python_test] = match[2]
                if match := SHELL_SIGNAL.search(line):
                    self.signals[python_test or match[2]] = match[1]
                    self.failed_output.append(output)
        self.python_skips |= python_skips
        # A process that was killed leaves a test without a result, and not always a line on how it ended.
        for name in dict.fromkeys(unfinished + list(exits)):
            self.ended[name] = exits.get(name, "no result"), outputs.get(name, [])
            self.swift[name] = None
            self.failed_output.append(outputs.get(name, []))

    def skips(self):
        """The skipped tests by why they may be skipped, and those that may not be."""
        expected, unexpected = collections.Counter(), []
        for name, reason in [*self.swift.items(), *self.python_skips.items()]:
            if reason is None:
                continue
            subject = " ".join(VARIABLE.findall(reason)) or reason
            kind = next((kind for kind, reasons in EXPECTED_SKIPS.items() if reasons.search(subject)), None)
            if kind:
                expected[kind] += 1
            else:
                unexpected.append(f"{name}: {reason}")
        return expected, unexpected

    def summary(self, expected, unexpected):
        ran = sum(reason is None for reason in self.swift.values())
        skipped = sum(expected.values()) + len(unexpected)
        kinds = [f"{count} {kind}" for kind, count in expected.most_common()]
        kinds += [f"{len(unexpected)} that should have run"] if unexpected else []
        return (f"{ran} Swift tests and {self.python_count - len(self.python_skips)} Python tests ran, "
                f"{skipped} were skipped{': ' if kinds else ''}{', '.join(kinds)}.")


def crash_reports(since):
    # ReportCrash writes a report shortly after the process ends.
    deadline = time.monotonic() + 30
    while True:
        reports = sorted((path for path in glob.glob(f"{CRASH_REPORTS}/*.ips") if os.path.getmtime(path) >= since),
                         key=os.path.getmtime)
        if reports or time.monotonic() > deadline:
            return reports[:3]
        time.sleep(2)


def describe_crash(path):
    lines = [f"Crash report {os.path.basename(path)}:"]
    try:
        with open(path, encoding="utf-8", errors="replace") as report:
            report.readline()
            body = json.load(report)
        exception, termination = body.get("exception", {}), body.get("termination", {})
        lines.append(f"  {exception.get('type')} {exception.get('signal')} ({termination.get('indicator')})")
        for image, messages in (body.get("asi") or {}).items():
            lines += [f"  {image}: {message}" for message in messages]
        thread = body["threads"][body.get("faultingThread", 0)]
        lines.append(f"  Crashed thread queue: {thread.get('queue', 'none')}")
        images = body.get("usedImages", [])
        for frame in thread["frames"][:CRASH_FRAMES]:
            index = frame.get("imageIndex", -1)
            image = images[index].get("name", "?") if 0 <= index < len(images) else "?"
            symbol = frame.get("symbol", hex(frame.get("imageOffset", 0)))
            source = ":".join(str(part) for part in (frame.get("sourceFile"), frame.get("sourceLine")) if part)
            source = f" ({source})" if source else ""
            lines.append(f"    {image} {symbol}{source}")
    except (OSError, ValueError, KeyError, IndexError, TypeError) as error:
        lines.append(f"  Unreadable: {error}")
    return lines


def system_events(output):
    # A SIGKILLed process leaves no crash report and SwiftPM prints no signal,
    # so look for whatever ended it in the system log. The complete window
    # goes to the job log; the annotation keeps the lines that look relevant.
    match = next(filter(None, map(XCTEST_PROCESS.search, output)), None)
    if not match:
        return ["  Unavailable: no time in the test's output"]
    started = time.mktime(time.strptime(match[1], "%Y-%m-%d %H:%M:%S"))
    def local(timestamp):
        return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(timestamp))
    try:
        result = subprocess.run(["/usr/bin/log", "show", "--start", local(started - SYSTEM_LOG_BEFORE),
                                 "--end", local(started + SYSTEM_LOG_AFTER), "--style", "compact",
                                 "--predicate", SYSTEM_LOG_PREDICATE], capture_output=True, text=True, timeout=180)
        events = [line for line in result.stdout.splitlines()[1:] if line.strip()]
    except (OSError, subprocess.SubprocessError) as error:
        return [f"  Unavailable: {error}"]
    print("::group::System log from the start of the test process")
    print("\n".join(events))
    print("::endgroup::")
    def relevant(line):
        # Compact lines are: date time type process[pid:tid] message.
        fields = line.split(None, 4)
        mentions_xctest = len(fields) == 5 and not fields[3].startswith("xctest[") and "xctest" in fields[4]
        return mentions_xctest or SYSTEM_LOG_KEYWORDS.search(line)
    selected = [f"  {line}" for line in events if relevant(line)]
    return selected[-SYSTEM_LOG_LINES:] or [f"  Nothing relevant in {len(events)} lines"]


def new_diagnostic_reports(since):
    paths = glob.glob(f"{CRASH_REPORTS}/**/*", recursive=True)
    paths += glob.glob("/Library/Logs/DiagnosticReports/**/*", recursive=True)
    names = sorted(os.path.basename(path) for path in paths if os.path.isfile(path) and os.path.getmtime(path) >= since)
    return [f"  {name}" for name in names] or ["  None"]


outcome, log_path, memory_path, engine_log_path, engine_memory_path = sys.argv[1:6]
results, tails, complete = TestResults(), [], False
for path in log_path, engine_log_path:
    lines = read_lines(path)
    tails.append(lines[-TAIL_LINES // 2:])
    results.read(lines)
    if path == log_path:
        complete = any(reason is None for reason in results.swift.values()) and results.python_count > 0
expected, unexpected = results.skips()
memory = [("Memory", read_lines(memory_path)), ("Memory with the CAD engine", read_lines(engine_memory_path))]
peaks = [f"{title}: {memory_peaks(samples)}" for title, samples in memory]
listed = [f"  {skip}" for skip in unexpected[:SKIP_LINES]]
if len(unexpected) > SKIP_LINES:
    listed.append(f"  and {len(unexpected) - SKIP_LINES} more")

if outcome == "success":
    summary = [results.summary(expected, unexpected), *peaks]
    if unexpected:
        annotate("error", "Tests were skipped that CI must run", "\n".join([
            "Skipped tests:", *listed, "If CI cannot run one, add why to EXPECTED_SKIPS in report_test_run.py.", *summary]))
        sys.exit(1)
    if not complete:
        annotate("error", "The logs show no test results", "\n".join(summary))
        sys.exit(1)
    annotate("notice", "Tests", "\n".join(summary))
    sys.exit(0)

report = []
if results.failed:
    report += ["Failed tests:"] + [f"  {name}" for name in results.failed]
deaths = {name: exit for name, (exit, _) in results.ended.items()} | results.signals
if deaths:
    report += ["Test processes that ended during their test:"] + [f"  {name}: {exit}" for name, exit in deaths.items()]
    since = os.stat(log_path).st_birthtime
    for path in crash_reports(since):
        report += describe_crash(path)
    report += ["New diagnostic reports:"] + new_diagnostic_reports(since)
if results.ended:
    name, (_, output) = next(iter(results.ended.items()))
    report += [f"System log from the start of {name}:"] + system_events(output)
if unexpected:
    report += ["Skipped tests that CI must run:"] + listed
for (title, samples), peak in zip(memory, peaks):
    if samples:
        report += [peak] + [f"  {line}" for line in samples[-MEMORY_LINES:]]
outputs = [[line for line in output if not XCTEST_SUMMARY.match(line)] for output in (results.failed_output or tails)[:FAILED_OUTPUTS]]
report += ["Last output:"] + [line for output in outputs for line in output[-max(TAIL_LINES // len(outputs), 10):]]
annotate("error", "Test failures", "\n".join(line[:LINE_LIMIT] for line in report))
sys.exit(1)
