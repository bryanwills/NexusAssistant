#!/usr/bin/env bash
# Runs the Foundation-only voice logic tests (exit phrases) on Linux or anywhere with Docker,
# without Xcode. Copies the files into a throwaway Swift package and runs `swift test`.
#
# Usage: scripts/test-voice-logic.sh
# Needs Docker. Set SWIFT_IMAGE to use another toolchain image (default swift:6.2-noble).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
image="${SWIFT_IMAGE:-swift:6.2-noble}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/Sources/VoiceCore" "$work/Tests/VoiceCoreTests"
cp "$repo/NexusAI/NexusAI/Voice/VoiceExitPhrases.swift" "$work/Sources/VoiceCore/"
cp "$repo/NexusAI/NexusAITests/VoiceExitPhrasesTests.swift" "$work/Tests/VoiceCoreTests/"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "VoiceCore",
    targets: [
        .target(name: "VoiceCore"),
        .testTarget(name: "VoiceCoreTests", dependencies: ["VoiceCore"]),
    ]
)
SWIFT

docker run --rm -v "$work:/pkg" -w /pkg "$image" swift test 2>&1
