#!/bin/sh
# CommandLineTools does not always find the Testing macro plugin on its own.
cd "$(dirname "$0")/.."
exec swift test -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" "$@"
