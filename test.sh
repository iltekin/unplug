#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build/Tests
cp -R Resources/*.lproj build/Tests/
swiftc -D TESTING -module-cache-path build/ModuleCache Sources/main.swift Tests/DisplayTests.swift -o build/Tests/DisplayTests
for language in en tr; do
    build/Tests/DisplayTests -AppleLanguages "($language)"
done
