#!/bin/zsh
# Build an isolated research executable; preserve the ordinary generator.
set -e
setopt extended_glob
cd "$(dirname "$0")"
DESTINATION=${1:?Provide a new output directory}
mkdir "$DESTINATION"
DESTINATION=$(cd "$DESTINATION" && pwd)
for PRODUCT in BattleCoreStatic BattleObservationStatic BattleTrackingStatic; do
    swift build --disable-sandbox --package-path ../Core -c release --product "$PRODUCT" >&2
done
CORE_BIN=$(swift build --disable-sandbox --package-path ../Core -c release --show-bin-path)
../tools/battle-video/.venv/bin/python - "$DESTINATION" <<'PY'
from pathlib import Path
import sys
source = Path('main.swift').read_text()
marker = 'if CommandLine.arguments.contains("--belief-lab") {'
assert source.count(marker) == 1
hook = 'if CommandLine.arguments.contains("--video-tactic-protocol") {\n    try VideoTacticLab.run()\n    exit(0)\n}\n\n'
hook += 'if CommandLine.arguments.contains("--endgame-protocol") {\n    try EndgameDiagnostic.run()\n    exit(0)\n}\n\n'
Path(sys.argv[1], 'main.swift').write_text(source.replace(marker, hook + marker))
PY
ENGINE=(../PokeParty/Engine/*.swift~*/(ShadowBattler|SwitchTracker|ShieldTracker|EnergyTracker|BattleAdvisor|HPTracker).swift)
swiftc -O -I "$CORE_BIN" -I "$CORE_BIN/Modules" -L "$CORE_BIN" -lBattleCoreStatic -lBattleObservationStatic -lBattleTrackingStatic \
    -o "$DESTINATION/generate" "$DESTINATION/main.swift" VideoTacticLab.swift EndgameDiagnostic.swift BeliefSwitchLab.swift PublicChampionPilot.swift \
    PublicTrackerAudit.swift PublicOpponentStyle.swift PublicBattleAgent.swift "${ENGINE[@]}" \
    ../PokeParty/Services/OpponentNameMatcher.swift ../PokeParty/Services/OpponentTypeReader.swift \
    ../PokeParty/Engine/Meta/*.swift ../PokeParty/Models/*.swift
cp -R "$CORE_BIN/PokePartyCore_BattleCore.bundle" "$DESTINATION/"
