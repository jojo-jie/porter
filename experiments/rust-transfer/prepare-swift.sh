#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || "$1" != /* || ! -d "$1" ]]; then
    echo "Usage: $0 /absolute/path/to/fresh-temporary-directory" >&2
    exit 2
fi

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work="$1/swift"
# Require a fresh destination so a previous build cannot change this baseline.
mkdir "$work"
cp -R "$repo/Package.swift" "$repo/Sources" "$work/"
mkdir -p "$work/Tests/PorterAppTests"
cp "$here/SwiftBench.swift" "$work/Tests/PorterAppTests/"
cd "$work"
swift build -c release --build-tests -Xswiftc -enable-testing
