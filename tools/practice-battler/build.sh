#!/bin/zsh
# Offline tools for the practice battler (docs/PLAN_practice_battler.md). Builds against the app's real
# reader sources, so there is nothing to keep in sync. Binaries go to tools/practice-battler/bin/.
#
#   replay [--rescore] <session folder>   (--rescore: only the trackers, over the saved readings.jsonl)
#                             runs a recorded session (recordings/<name>/) through BattleFrameReader, writes
#                             readings.jsonl + replay-summary.txt there and prints the summary
#   hud    <frames dir> <mirror|hub> <frame…>   runs the HP-bar / charged-button / switch-card readers on frames
#   buttons <session folder> [from to]   re-reads the charged-move buttons only (no OCR) where readings.jsonl had
#                             move names; prints fills in the time range and a jitter score (fill drops)
#   view   <frames dir> <mirror|hub> <out.jpg> <x0> <x1> <y0> <y1> <cols> <tileWidth> <frame…>
#                             crops frames to the phone's screen and tiles a region, for looking at the pixels
set -e
cd "$(dirname "$0")"
S=../../PokeParty/Services
mkdir -p bin
READERS=($S/BattleFrameReader.swift $S/BattleHeaderReader.swift $S/OpponentStripReader.swift $S/OpponentTypeReader.swift $S/ShieldReadingFilter.swift $S/PhoneLink.swift $S/ScreenCrop.swift $S/BattleHUDReader.swift $S/TouchRingReader.swift)
swiftc -O -D BETA_SCAN -o bin/replay replay/main.swift replay/stub.swift ../../PokeParty/Store/BattleReplay.swift ../../PokeParty/Engine/SwitchTracker.swift ../../PokeParty/Engine/ShieldTracker.swift ../../PokeParty/Engine/EnergyTracker.swift ../../PokeParty/Engine/ShadowBattler.swift "${READERS[@]}"
swiftc -O -o bin/hud hud/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/view view/main.swift $S/ScreenCrop.swift
swiftc -O -o bin/buttons buttons/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/taps taps/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/hp hp/main.swift replay/stub.swift ../../PokeParty/Engine/HPTracker.swift "${READERS[@]}"
echo "Built tools/practice-battler/bin/{replay,hud,view,buttons,taps,hp}"
