#!/bin/zsh
# Enforce the checked library boundary and verify that unsafe sharing is rejected.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
python3 - <<'CHECK'
from pathlib import Path
import re

escapes = re.compile(r"@unchecked\s+Sendable|nonisolated\s*\(\s*unsafe\s*\)|@preconcurrency|\bassumeIsolated\s*\(")
paths = list(Path("Core/Sources").rglob("*.swift"))
paths += [Path(path) for path in [
    "PokeParty/Engine/BattleAdvisor.swift", "PokeParty/Engine/TeamOptimizer.swift",
    "PokeParty/Engine/CoreLimit.swift", "PokeParty/Engine/FormPrintGallery.swift",
    "PokeParty/Services/BattleFrameReader.swift", "PokeParty/Store/ShadowReader.swift",
    "PokeParty/Store/BattleReplay.swift",
]]
for path in sorted(paths):
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if escapes.search(line):
            raise SystemExit(f"{path}:{number}: unchecked concurrency escape in protected code")
if re.search(r"swiftLanguageMode\(\.v[45]\)", Path("Core/Package.swift").read_text()):
    raise SystemExit("Core/Package.swift: targets must use Swift 6")
CHECK
swift build --package-path Core --target BattleTracking "$@"
BIN=$(swift build --package-path Core --show-bin-path "$@")
CHECK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pokeparty-concurrency.XXXXXX")
trap 'rm -rf "$CHECK_DIR"' EXIT

cat > "$CHECK_DIR/values.swift" <<'SWIFT'
import BattleCore
import BattleObservation
import BattleTracking
func requireSendable<T: Sendable>(_: T.Type) {}
requireSendable(BattlePokemon.self)
requireSendable(BattleSnapshot.self)
requireSendable(HPTracker.self)
requireSendable(EnergyTracker.self)
requireSendable(ShieldTracker.self)
requireSendable(SwitchTracker.self)
requireSendable(TempoTracker.self)
SWIFT
swiftc -typecheck -swift-version 6 -strict-concurrency=complete -module-cache-path "$CHECK_DIR/module-cache" -I "$BIN" -I "$BIN/Modules" "$CHECK_DIR/values.swift"

for TYPE in Battle BlindLedger; do
    cat > "$CHECK_DIR/rejected.swift" <<SWIFT
import BattleCore
func requireSendable<T: Sendable>(_: T.Type) {}
requireSendable($TYPE.self)
SWIFT
    if swiftc -typecheck -swift-version 6 -strict-concurrency=complete -module-cache-path "$CHECK_DIR/module-cache" -I "$BIN" -I "$BIN/Modules" "$CHECK_DIR/rejected.swift" > "$CHECK_DIR/diagnostics" 2>&1; then
        print -u2 "ERROR: $TYPE unexpectedly permits concurrent sharing"
        exit 1
    fi
    # A module-loading or SDK failure is not evidence that isolation is enforced.
    if ! rg -q "does not conform to.*Sendable" "$CHECK_DIR/diagnostics"; then
        cat "$CHECK_DIR/diagnostics" >&2
        exit 1
    fi
done
print "Concurrency boundaries verified."
