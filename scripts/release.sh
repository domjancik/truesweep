#!/bin/sh
# Builds universal (arm64 + x86_64) TrueSweep.app and tsweep, zipped into dist/ for a GitHub release.
# VERSION (e.g. 0.1.7) is required; CI passes 0.1.<run number>.
set -eu
cd "$(dirname "$0")/.."
: "${VERSION:?set VERSION, e.g. VERSION=0.1.0}"
export VERSION
ARCH_FLAGS="--arch arm64 --arch x86_64" ./scripts/bundle.sh
swift build -c release --arch arm64 --arch x86_64 --product tsweep
rm -rf dist && mkdir dist
ditto -c -k --keepParent TrueSweep.app dist/TrueSweep.zip
tar -czf dist/tsweep-macos.tar.gz -C "$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)" tsweep
shasum -a 256 dist/*
