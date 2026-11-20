#!/bin/zsh
# Offline tools for the practice battler (docs/PLAN_practice_battler.md). Builds against the app's real
# reader sources, so there is nothing to keep in sync. Binaries go to tools/practice-battler/bin/.
#
#   replay <session folder>   runs a recorded session (recordings/<name>/) through BattleFrameReader, writes
#                             readings.jsonl + replay-summary.txt there and prints the summary
#   hud    <frames dir> <mirror|hub> <frame…>   runs the HP-bar / charged-button / switch-card readers on frames
#   view   <frames dir> <mirror|hub> <out.jpg> <x0> <x1> <y0> <y1> <cols> <tileWidth> <frame…>
#                             crops frames to the phone's screen and tiles a region, for looking at the pixels
set -e
cd "$(dirname "$0")"
S=../../PokeParty/Services
mkdir -p bin
READERS=($S/BattleFrameReader.swift $S/BattleHeaderReader.swift $S/OpponentStripReader.swift $S/OpponentTypeReader.swift $S/ShieldReadingFilter.swift $S/PhoneLink.swift $S/ScreenCrop.swift $S/BattleHUDReader.swift)
swiftc -O -D BETA_SCAN -o bin/replay replay/main.swift replay/stub.swift ../../PokeParty/Store/BattleReplay.swift ../../PokeParty/Engine/SwitchTracker.swift ../../PokeParty/Engine/ShieldTracker.swift "${READERS[@]}"
swiftc -O -o bin/hud hud/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/view view/main.swift $S/ScreenCrop.swift
echo "Built tools/practice-battler/bin/{replay,hud,view}"
