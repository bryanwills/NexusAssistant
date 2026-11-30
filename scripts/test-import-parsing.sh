#!/usr/bin/env bash
# Runs the import parser tests on Linux (or anywhere with Docker), without Xcode.
# It copies the Foundation-only import files into a throwaway Swift package and runs `swift test`.
#
# Usage: scripts/test-import-parsing.sh
# Needs Docker. Set SWIFT_IMAGE to use another toolchain image (default swift:6.2-noble).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
image="${SWIFT_IMAGE:-swift:6.2-noble}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/Sources/ImportCore" "$work/Tests/ImportCoreTests"
cp "$repo/NexusAI/NexusAI/Import/ExportParsing.swift" \
   "$repo/NexusAI/NexusAI/Import/ZipReader.swift" \
   "$repo/NexusAI/NexusAI/Import/ExportLocator.swift" \
   "$work/Sources/ImportCore/"
cp "$repo/NexusAI/NexusAITests/ClaudeImportTests.swift" "$work/Tests/ImportCoreTests/"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ImportCore",
    targets: [
        .target(name: "ImportCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ImportCoreTests", dependencies: ["ImportCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
SWIFT

docker run --rm -v "$work:/pkg" -w /pkg "$image" swift test 2>&1
