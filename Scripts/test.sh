#!/bin/bash
# Arguments are for `swift test`. The tests are built first, so with -v it shows
# the output of every test, and why one was skipped, without the compiler's commands.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
RUNTIME_PAYLOAD="$("$ROOT/Scripts/prepare-runtime.sh")"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/lad-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/lad-swift-cache}"
swift build --build-tests --disable-sandbox --arch arm64
# A test that uses the CAD runtime doesn't wait long enough for its installation.
swift test --skip-build --disable-sandbox --arch arm64 --filter '^LADTests\.CADRuntimeManagerTests/testTheRuntimeOfTheTestsIsReady$'
swift test --skip-build --parallel --disable-sandbox --arch arm64 "$@"
"$RUNTIME_PAYLOAD/expanded/python/bin/python3" -m unittest discover -s Engine/tests -v
