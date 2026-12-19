#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build
swiftc -D TESTING -module-cache-path build/ModuleCache Sources/main.swift Tests/DisplayTests.swift -o build/DisplayTests
build/DisplayTests
