#!/bin/bash
# The rules, the events that input is made of, then the server itself, reading only. No event is sent: it would act on the real screen.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -parse-as-library Sources/Typing.swift tests/typing_test.swift -o build/typing-test
build/typing-test
swiftc -parse-as-library -swift-version 5 Sources/Plan.swift tests/plan_test.swift -o build/plan-test
build/plan-test
swiftc -parse-as-library -swift-version 5 Sources/Input.swift tests/input_test.swift -o build/input-test
build/input-test
./build.sh
python3 tests/lines.py build/computer-use-mac
python3 tests/server.py build/computer-use-mac
swiftc -swift-version 5 tests/page.swift -o build/page-test
python3 tests/page.py build/computer-use-mac build/page-test
