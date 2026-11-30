#!/bin/zsh
# Print the release library's directory for legacy tools that still compile
# app-specific sources with swiftc. Build output goes to stderr.
set -e
CORE_ROOT=$(cd "$(dirname "$0")/../Core" && pwd)
swift build --package-path "$CORE_ROOT" -c release --product BattleCoreStatic >&2
swift build --package-path "$CORE_ROOT" -c release --product BattleObservationStatic >&2
swift build --package-path "$CORE_ROOT" -c release --product BattleTrackingStatic >&2
swift build --package-path "$CORE_ROOT" -c release --show-bin-path
