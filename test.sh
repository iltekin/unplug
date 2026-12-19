#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build/Tests
flags=(-swift-version 6 -warnings-as-errors -module-cache-path build/ModuleCache)
swiftc "${flags[@]}" Sources/DisplaySnapshot.swift Sources/DisplayManager.swift Sources/DisplayChecks.swift \
    Tests/FakeDisplays.swift Tests/DisplayTests.swift -o build/Tests/DisplayTests
build/Tests/DisplayTests
if [[ "${1:-}" == "--core" ]]; then exit 0; fi

sources=(Sources/*.swift)
for arch in arm64 x86_64; do
    swiftc "${flags[@]}" -typecheck -target "$arch-apple-macos13" "${sources[@]}"
done
cp -R Resources/*.lproj build/Tests/
swiftc "${flags[@]}" "${sources[@]:#Sources/main.swift}" Tests/FakeDisplays.swift Tests/MenuTests.swift -o build/Tests/MenuTests
for language in en tr; do
    build/Tests/MenuTests -AppleLanguages "($language)"
done
