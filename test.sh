#!/bin/sh
# Builds and runs the tests. "./test.sh undo" runs only those with "undo" in the name.
set -e
cd "$(dirname "$0")"
mkdir -p .build
xcrun swiftc -Onone -swift-version 5 -module-name RehearseTests Sources/Core/*.swift Tests/main.swift -o .build/tests
exec .build/tests "$@"
