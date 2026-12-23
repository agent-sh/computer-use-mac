#!/bin/bash
# The typing rule, then the server itself, reading only. Input is not tested here: it would act on the real screen.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -parse-as-library Sources/Typing.swift tests/typing_test.swift -o build/typing-test
build/typing-test
./build.sh
python3 tests/server.py build/computer-use-mac
