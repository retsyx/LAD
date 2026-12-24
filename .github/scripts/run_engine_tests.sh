#!/bin/bash
# usage: LAD_RUN_ENGINE_TESTS=1 run_engine_tests.sh TEST_LOG
#
# Run the Swift tests that `Scripts/test.sh -v` skipped, according to its output,
# because they need the CAD engine. One of them can keep four CAD processes of
# 800 MB each, half of the runner's memory, so only one runs at a time.
set -euo pipefail
tests="$(sed -nE 's|^.*-\[([^] ]+) ([^] ]+)\] : Test skipped.*LAD_RUN_ENGINE_TESTS.*$|\1/\2|p' "$1" | sort -u)"
[[ -n "$tests" ]] || { echo "No Swift test was skipped for want of the CAD engine: $1 shows no test run, or the tests name another variable." >&2; exit 1; }
swift test --skip-build --parallel --num-workers 1 --disable-sandbox --arch arm64 -v --filter "^($(paste -sd '|' - <<< "$tests"))\$"
