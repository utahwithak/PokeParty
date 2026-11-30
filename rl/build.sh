#!/bin/zsh
# Build the policy generator against the packaged simulation core and the
# remaining app analyses. All shared battle mechanics come from BattleCore.
set -e
cd "$(dirname "$0")"
CORE_BIN=$(../scripts/build-core.sh)
setopt extended_glob
ENGINE=(../PokeParty/Engine/*.swift~*/(ShadowBattler|SwitchTracker|ShieldTracker|EnergyTracker|BattleAdvisor|HPTracker).swift)
swiftc -O -I "$CORE_BIN" -I "$CORE_BIN/Modules" -L "$CORE_BIN" -lBattleCoreStatic -lBattleObservationStatic -lBattleTrackingStatic -o generate \
    main.swift BeliefSwitchLab.swift PublicChampionPilot.swift PublicTrackerAudit.swift PublicOpponentStyle.swift PublicBattleAgent.swift "${ENGINE[@]}" ../PokeParty/Services/OpponentNameMatcher.swift ../PokeParty/Services/OpponentTypeReader.swift ../PokeParty/Engine/Meta/*.swift ../PokeParty/Models/*.swift
cp -R "$CORE_BIN/PokePartyCore_BattleCore.bundle" .
echo "Built rl/generate"
