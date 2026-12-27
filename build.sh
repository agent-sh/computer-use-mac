#!/bin/bash
# Build build/computer-use-mac and build/computer-use-mac-indicator.
# Pass --universal to compile arm64 + x86_64 slices and lipo them together.
# Set SIGN="Apple Development: ..." for a lasting code signature (default: ad-hoc "-").
set -euo pipefail

cd "$(dirname "$0")"

UNIVERSAL=0
while [ $# -gt 0 ]; do
    case "$1" in
        --universal)
            UNIVERSAL=1
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./build.sh [--universal]

Builds build/computer-use-mac and build/computer-use-mac-indicator targeting macOS 15.0+.
  --universal   Build arm64 + x86_64 universal binaries via lipo
  SIGN=...      Optional codesign identity (default: ad-hoc "-")
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

mkdir -p build

SIGN_ID="${SIGN:--}"
SIGN_ARGS=(--force --options runtime --sign "$SIGN_ID")

build_target() {
    local name="$1"
    local out="build/$name"
    shift
    local sources=("$@")

    if [ "$UNIVERSAL" -eq 1 ]; then
        local arm_out="${out}.arm64"
        local x86_out="${out}.x86_64"
        rm -f "$arm_out" "$x86_out" "$out"
        swiftc -O -swift-version 5 -target arm64-apple-macos15.0 "${sources[@]}" -o "$arm_out"
        swiftc -O -swift-version 5 -target x86_64-apple-macos15.0 "${sources[@]}" -o "$x86_out"
        lipo -create -output "$out" "$arm_out" "$x86_out"
        rm -f "$arm_out" "$x86_out"
    else
        local arch
        arch="$(uname -m)"
        if [ "$arch" != "arm64" ] && [ "$arch" != "x86_64" ]; then
            arch="arm64"
        fi
        swiftc -O -swift-version 5 -target "${arch}-apple-macos15.0" "${sources[@]}" -o "$out"
    fi

    codesign "${SIGN_ARGS[@]}" "$out" 2>/dev/null || codesign --force --sign "$SIGN_ID" "$out"
}

build_target "computer-use-mac" Sources/*.swift
build_target "computer-use-mac-indicator" Indicator/main.swift

if [ "$UNIVERSAL" -eq 1 ]; then
    echo "Built universal binaries: build/computer-use-mac build/computer-use-mac-indicator"
else
    echo "Built build/computer-use-mac and build/computer-use-mac-indicator"
fi
