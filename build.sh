#!/bin/sh
# Builds ./camcolorreveal as one program for Apple silicon and Intel Macs.
set -e
cd "$(dirname "$0")"
[ "$(uname -s)" = "Darwin" ] || { echo "camcolorreveal builds on macOS only." >&2; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "Install Apple's Command Line Tools first: xcode-select --install" >&2; exit 1; }
mkdir -p build
swiftc -O -suppress-warnings -target arm64-apple-macos12 camcolorreveal.swift -o build/camcolorreveal-arm64
swiftc -O -suppress-warnings -target x86_64-apple-macos13 camcolorreveal.swift -o build/camcolorreveal-x86_64
lipo -create build/camcolorreveal-arm64 build/camcolorreveal-x86_64 -output camcolorreveal
codesign -s - -f camcolorreveal 2>/dev/null
echo "built ./camcolorreveal ($(lipo -archs camcolorreveal)). Run it with: ./camcolorreveal"
