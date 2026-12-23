#!/bin/bash
# Build build/computer-use-mac. SIGN names a certificate; without one the signature is temporary.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 Sources/*.swift -o build/computer-use-mac
codesign --force --options runtime --sign "${SIGN:--}" build/computer-use-mac 2>/dev/null
echo "Built build/computer-use-mac"
