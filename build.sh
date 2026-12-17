#!/bin/sh
# Builds ./holdhue as one program for Apple silicon and Intel Macs.
set -e
cd "$(dirname "$0")"
[ "$(uname -s)" = "Darwin" ] || { echo "holdhue builds on macOS only." >&2; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "Install Apple's Command Line Tools first: xcode-select --install" >&2; exit 1; }
mkdir -p build
swiftc -O -suppress-warnings -target arm64-apple-macos12 holdhue.swift -o build/holdhue-arm64
swiftc -O -suppress-warnings -target x86_64-apple-macos13 holdhue.swift -o build/holdhue-x86_64
lipo -create build/holdhue-arm64 build/holdhue-x86_64 -output holdhue
codesign -s - -f holdhue 2>/dev/null
echo "built ./holdhue ($(lipo -archs holdhue)). Run it with: ./holdhue"
