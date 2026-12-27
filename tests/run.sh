#!/bin/bash
# Run all Swift unit tests, build binaries, and execute protocol, indicator, WebKit, and live E2E suites.
# All live tests run in background mode without stealing focus and restore user clipboard losslessly.
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p build

UNIT_ONLY=0
if [ "${1:-}" = "--unit-only" ]; then
    UNIT_ONLY=1
fi

echo "==> Running Swift unit tests"
swiftc -parse-as-library -swift-version 5 Sources/Typing.swift tests/typing_test.swift -o build/typing-test
build/typing-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift tests/plan_test.swift -o build/plan-test
build/plan-test

swiftc -parse-as-library -swift-version 5 Sources/Input.swift tests/input_test.swift -o build/input-test
build/input-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift Sources/AXQuery.swift tests/axquery_test.swift -o build/axquery-test
build/axquery-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift Sources/Vision.swift tests/vision_test.swift -o build/vision-test
build/vision-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift Sources/Wait.swift tests/wait_test.swift -o build/wait-test
build/wait-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift Sources/MacOS.swift tests/macos_test.swift -o build/macos-test
build/macos-test

swiftc -parse-as-library -swift-version 5 Sources/Plan.swift Sources/AXQuery.swift Sources/HTTP.swift tests/http_test.swift -o build/http-test
build/http-test

if [ "$UNIT_ONLY" -eq 1 ]; then
    echo "ALL SWIFT UNIT TESTS PASSED"
    exit 0
fi

echo "==> Building binaries"
./build.sh

echo "==> Running JSON-RPC framing tests (tests/lines.py)"
python3 tests/lines.py build/computer-use-mac

echo "==> Running MCP contract tests (tests/server.py)"
python3 tests/server.py build/computer-use-mac

echo "==> Running indicator IPC tests (tests/indicator_test.py)"
python3 tests/indicator_test.py build/computer-use-mac-indicator

echo "==> Running WebKit visible_only tests (tests/page.py)"
swiftc -swift-version 5 tests/page.swift -o build/page-test
python3 tests/page.py build/computer-use-mac build/page-test

echo "==> Running live E2E AppKit fixture tests (tests/live_e2e.py)"
swiftc -O -swift-version 5 tests/fixture_app.swift -o build/fixture-app
python3 tests/live_e2e.py build/computer-use-mac build/fixture-app

echo "ALL TEST SUITES PASSED"
