#!/bin/zsh
# Offline tools for the practice battler (docs/PLAN_practice_battler.md). Builds against the app's real
# reader sources, so there is nothing to keep in sync. Binaries go to tools/practice-battler/bin/.
#
#   replay [--rescore [--buttons] [--hp]] <session folder>   (--rescore: only the trackers, over the saved readings.jsonl;
#                             --hp: re-read the HP bars at full precision for the opponent model)
#                             runs a recorded session (recordings/<name>/) through BattleFrameReader, writes
#                             readings.jsonl + replay-summary.txt there and prints the summary
#   hud    <frames dir> <mirror|hub> <frame…>   runs the HP-bar / charged-button / switch-card readers on frames
#   buttons <session folder> [from to]   re-reads the charged-move buttons only (no OCR) where readings.jsonl had
#                             move names; prints fills in the time range and a jitter score (fill drops)
#   getready <session folder> [from to]   runs the driver's banner-only "Get Ready!" watch (GetReadyReader) on every
#                             frame, against the full OCR's reads in readings.jsonl, with its time per frame
#   formprints --export|--eval|--write …   sprite feature prints for telling forms apart (see formprints/main.swift)
#   view   <frames dir> <mirror|hub> <out.jpg> <x0> <x1> <y0> <y1> <cols> <tileWidth> <frame…>
#                             crops frames to the phone's screen and tiles a region, for looking at the pixels
set -e
cd "$(dirname "$0")"
S=../../PokeParty/Services
mkdir -p bin
READERS=($S/BubbleReader.swift $S/BattleFrameReader.swift $S/BattleHeaderReader.swift $S/OpponentStripReader.swift $S/OpponentTypeReader.swift $S/ShieldReadingFilter.swift $S/PhoneLink.swift $S/ScreenCrop.swift $S/BattleHUDReader.swift $S/TouchRingReader.swift)
E=../../PokeParty/Engine M=../../PokeParty/Models
# The opponent model's catalog needs the game-master models, the type chart and the IV math.
OPPONENT=($E/OpponentTracker.swift $E/OpponentCatalog.swift $E/HPTracker.swift $E/TypeChart.swift $M/Pokemon.swift $M/Move.swift $M/RankingEntry.swift $S/IVCalculator.swift $S/OpponentNameMatcher.swift $S/OpponentSprite.swift $E/FormPrintGallery.swift $E/ChargeTiming.swift)
# The shield advisor runs the battle engine's shield logic.
ENGINE=($E/BattleAdvisor.swift $E/EndgameSolver.swift $E/ThrowRules.swift $E/ThrowObservation.swift $E/ThrowAlert.swift $E/ActionLogic.swift $E/Battle.swift $E/BattlePokemon.swift $E/BattleMove.swift $E/DamageCalculator.swift $E/MatchupSimulator.swift $E/TimelineAction.swift $E/BattleLog.swift $E/ShieldPolicyNet.swift $E/PolicyMLP.swift $E/ShieldObservation.swift $E/ShieldSearch.swift
        $E/ThreeVThreeBattle.swift $E/FarmPolicyNet.swift $E/SwitchPolicyNet.swift $E/SwitchObservation.swift $E/BattleCoach.swift
        $E/BackLineGuess.swift $E/TeamFinder.swift $E/MetaGame.swift $M/Team.swift $M/League.swift)
swiftc -O -D BETA_SCAN -o bin/replay replay/main.swift replay/stub.swift ../../PokeParty/Store/BattleReplay.swift $E/SwitchTracker.swift $E/TempoTracker.swift $E/ShieldTracker.swift $E/EnergyTracker.swift $E/ShadowBattler.swift "${OPPONENT[@]}" "${ENGINE[@]}" "${READERS[@]}"
swiftc -O -o bin/hud hud/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/view view/main.swift $S/ScreenCrop.swift
swiftc -O -o bin/buttons buttons/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/taps taps/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/bubbles bubbles/main.swift replay/stub.swift "${READERS[@]}"
swiftc -O -o bin/getready getready/main.swift replay/stub.swift $S/GetReadyReader.swift "${READERS[@]}"
swiftc -O -o bin/formprints formprints/main.swift replay/stub.swift $S/OpponentSprite.swift $E/FormPrintGallery.swift "${READERS[@]}"
swiftc -O -o bin/hp hp/main.swift replay/stub.swift ../../PokeParty/Engine/HPTracker.swift "${READERS[@]}"
echo "Built tools/practice-battler/bin/{replay,hud,view,buttons,taps,hp,bubbles,getready,formprints}"
