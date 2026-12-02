# PokeParty

A native macOS app (SwiftUI) for Pokémon GO PvP — rankings, IV checking, and a
local battle simulator. Built as a Mac-first reimagining of
[PvPoke](https://pvpoke.com), with the long-term goal of running large-scale
3v3 team simulations locally.

## Features

- **Rankings browser** — browse PvPoke's rankings for Great, Ultra, and Master
  League, plus any currently active limited cups (e.g. Summer Cup), in a
  three-column Mac-native layout. Per-Pokémon detail shows stats, recommended
  moveset, key wins, and counters.
- **Battle simulator** — a full Swift port of PvPoke's 1v1 battle engine
  (turn loop, damage/type math, shield & charged-move AI, shadows, Mimikyu's
  Disguise). Simulate any Pokémon against its entire league meta at any shield
  scenario (0/1/2 per side) with a custom moveset, in ~0.3 s. Validated against
  PvPoke's published ratings (median error 13 rating points, ~90% win/loss
  agreement).
- **IV Rank Checker** — enter a Pokémon's IVs and see its rank and stat-product
  percentage across Little/Great/Ultra/Master for its whole evolution family,
  with configurable level caps (40/41/50/51).
- **Offline-friendly** — game data and rankings are fetched from pvpoke.com and
  cached persistently (SwiftData) with ETag revalidation, so the app works
  offline and only re-downloads when the data actually changes.

## Requirements

- macOS 14+ (built against a multiplatform SwiftUI target; macOS is the
  primary platform)
- Xcode 16+ to build

## Building

Open `PokeParty.xcodeproj` in Xcode and run the `PokeParty` scheme. The app
needs the **Outgoing Connections (Client)** App Sandbox entitlement (already
configured) to fetch data on first launch.

## Architecture notes

`Core/Package.swift` defines the local `PokePartyCore` package with three library modules.
It lives in `Core/` so Xcode only watches the package sources, not training output under `rl/` or `recordings/`.

- `Core/Sources/BattleCore/` — contains the deterministic
  1v1/3v3 battle mechanics, Pokémon/move models, IV math, shield search, and
  policy inference. Its policy JSON files are package resources, loaded through
  `Bundle.module`. Both the Xcode app and the benchmark CLI consume this module.
- `Core/Sources/BattleObservation/` — Foundation-only snapshot and HUD values used
  by the phone link, recorded sessions, screen readers, and trackers. Shared
  species, nickname, and party matching also lives here, independently of trackers.
- `Core/Sources/BattleTracking/` — HP, energy, shield, switch-timer, and roster/switch
  state machines.
  Depends on `BattleObservation` and `BattleCore`; no screen-reader or UI dependencies.
- `PokeParty/Engine/` — team analysis, ranking/search orchestration, coaching,
  and opponent inference.
  `BattleSituation.swift` defines the values passed from tracking to coaching;
  the advisor uses these independently of `ShadowBattler`.
- `PokeParty/Services/` — data loading (`DataService` + SwiftData-backed
  `ResourceCache`) and screen readers. Pure IV math lives in `BattleCore`; the main-actor
  `IVRankCache` remains in the app.
- `PokeParty/Store/` / `PokeParty/Views/` — observable state and the SwiftUI
  front end. `CoachingTasks` owns background advice by session and advice kind,
  forwards cancellation, and rejects superseded or stopped-session results.

## Package tests and command-line tools

From the repository root:

```sh
swift test --package-path Core
swift run --package-path Core -c release battle-bench Core/bench/data
```

Package tests run without an app host. App integration and observation tests
remain in the Xcode `PokePartyTests` target; run both suites when changing the
shared simulation code.

Concurrency protection is checked with:

```sh
zsh scripts/check-concurrency.sh
```

CI runs this check and the package tests. The check rejects unchecked concurrency
escapes in the shared libraries and the hardened app readers, advice, optimizer,
and gallery code. It also compiles positive `Sendable` checks for shared values
and verifies that mutable `Battle` and `BlindLedger` instances cannot be shared
as `Sendable` values. All package targets, including the benchmark, use Swift 6.
Plain `nonisolated` declarations retain normal compiler checking.

Live reading owns mutable frame state and full-screen Vision requests on separate
actors. Replay owns a synchronous, non-Sendable reader. The optimizer's memo
shards and pruning threshold are actors; simulations run outside them. Gallery
sessions own value snapshots and merge learning through the main actor when they
stop. Advice rollouts return task-local results for aggregation by their parent.

`rl/build.sh` and `tools/practice-battler/build.sh` still compile their app-specific
analyses/readers, but link `BattleCoreStatic`, `BattleObservationStatic`, and `BattleTrackingStatic` built
by `scripts/build-core.sh`.
They copy the core resource bundle beside their executables. `BattleCore` is the
automatically linked product for Xcode; the explicit static product supports
these existing `swiftc` entry points. The reader tools explicitly use Swift 6.
The offline RL generator still uses its legacy Swift language mode and has
unchecked parallel collection code; it is outside the hardened concurrency
boundary and needs a separate migration.

## Battle video collection and analysis

`tools/battle-video/video_pipeline.py` inventories creator channels, downloads a
bounded selection of videos with source metadata and available captions, and
analyzes local recordings. Use recordings available for your intended use;
creator-provided originals also work directly.

Set up its separate Python environment and local OCR helper:

```sh
zsh tools/battle-video/setup.sh
```

This requires macOS, Swift, FFmpeg/ffprobe, yt-dlp and Python 3.10–3.14. The setup
prefers `python3.14`; set `BATTLE_VIDEO_PYTHON` to select another supported Python.
Media tools can be installed with `brew install ffmpeg yt-dlp`. OCR uses Apple
Vision, with RapidOCR as an automatic fallback. Speech uses faster-whisper on the
CPU. The models download on first use; inference runs locally. Dependencies and
models are separate from the RL environment.

List candidate videos without downloading media:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/video_pipeline.py catalog \
  --channel 'CHANNEL_URL/videos' --limit 10 \
  --output tools/battle-video/data/catalog-001
```

Repeat `--channel` for multiple creators. Download selected video URLs, or pass a
channel/playlist URL with a bounded number of entries:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/video_pipeline.py download \
  'VIDEO_OR_CHANNEL_URL' --limit 3 \
  --output tools/battle-video/data/downloads
```

Channel lists belong in the ignored local `tools/battle-video/creators.json`
configuration. Screen a completed catalog before selecting downloads:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/video_pipeline.py screen \
  --catalog tools/battle-video/data/catalog-001/catalog.json \
  --output tools/battle-video/data/screening-001
```

`screening.json` separates battle candidates, discussion candidates and videos
requiring review, with matching phrases recorded for inspection. Routine
"Pokémon GO Battle League" suffixes do not count as evidence of gameplay.
"Top teams" titles remain ambiguous unless stronger evidence is present. League,
cup, tournament and Mega mentions are recorded as unverified format hints.

After analyzing short samples from selected downloads, repeat `screen` with
`--analysis /path/to/analysis-directory` for each sample. The analysis needs the
download's `source.info.json` metadata (picked up automatically beside the video,
or supplied with `analyze --metadata`). Battle UI phrases detected at least two
seconds apart flag potential battle footage. Discussion videos containing such
evidence are flagged as mixed content. A sample with no combat text remains
inconclusive; it is not rejected as having no battles. This is an inspectable
heuristic, not a calibrated content classifier or verified battle segmentation.
Even videos with battle evidence require segment review before training.

If YouTube requires sign-in, `download --cookies /path/to/cookies.txt` accepts a
user-supplied Netscape-format cookies file. Alternatively, explicitly pass
`--cookies-from-browser chrome` (or `firefox`, `safari`, etc.) to reuse an existing
signed-in browser session without exporting cookies to a separate file. These
options are mutually exclusive. The tool never reads browser profiles
automatically. Keep exported cookies outside tracked source files; pass the option only
when you intend to use that authenticated session. A blocked request retains its
log rather than trying alternate clients to evade the access check.

Downloads retain `.info.json` source metadata and available English VTT captions.
Each video has its own directory. The archive skips completed downloads on later
runs, and partial downloads can continue. Errors are retained in per-invocation
logs. Remote platform downloads depend on yt-dlp/platform support; authentication
and access restrictions are not bypassed.

Analyze a downloaded recording (substitute its actual path):

```sh
tools/battle-video/.venv/bin/python tools/battle-video/video_pipeline.py analyze \
  tools/battle-video/data/downloads/VIDEO_DIRECTORY/source.mkv \
  --output tools/battle-video/data/analysis-001 --fps 2 --transcribe
```

Use `--every-frame` instead of `--fps 2` to save every decoded frame. Actual
presentation timestamps are retained even for variable-frame-rate footage;
sampling selects existing frames rather than inventing intermediate ones. Use
`--start 120 --duration 30` for a clip, `--crop x:y:width:height` for a battle
screen embedded inside a larger layout, and `--model tiny.en` for a small speech
model. Crop coordinates are pixels from the displayed video's top-left corner.
OCR defaults to English for Vision; `--ocr-language` configures Vision while the
RapidOCR fallback uses its bundled model languages. `--language` configures
speech; `--ocr-backend vision|rapidocr|auto` selects the recognizer. `--skip-ocr`
extracts frames without text recognition. Speech runs only with `--transcribe`.
Saving every frame can consume considerable disk space; start with a short clip.

An analysis directory contains:

- `manifest.json`: source hash, settings, processing status, metadata and backend.
- `frames/` and `frames.jsonl`: JPEG images and original media timestamps.
- `ocr.jsonl`: text, confidence and normalized bounding boxes for each frame.
- `audio.wav`, `transcript.jsonl` and `transcript.txt`: when speech is requested,
  mono 16 kHz audio plus segment/word timestamps and readable commentary.
- `probe.json`, command JSON and logs: media details and processing evidence.

All timestamps are seconds on the original media timeline, including when a clip
starts later. They are not in-game turns. OCR boxes use a top-left origin and
refer to the saved, possibly cropped image. OCR and speech remain unreviewed
observations: they do not establish shields, HP, exact input times, hidden teams
or the correctness of commentary. Outputs are marked `trainingEligible: false`.
They need review before becoming training examples. Existing analysis directories
are never overwritten; interrupted runs retain partial outputs and their status.
Media, environments, models and generated binaries stay ignored by Git.

Run the pipeline tests with:

```sh
tools/battle-video/.venv/bin/python -m unittest discover \
  -s tools/battle-video -p 'test_*.py' -v
```

Implementation references: [yt-dlp](https://github.com/yt-dlp/yt-dlp),
[FFmpeg filters](https://ffmpeg.org/ffmpeg-filters.html),
[Apple Vision text recognition](https://developer.apple.com/documentation/vision/recognizing-text-in-images),
[faster-whisper](https://github.com/SYSTRAN/faster-whisper), and
[RapidOCR](https://github.com/RapidAI/RapidOCR).

### Reviewed examples and isolated tactic checks

`extract_examples.py` exports reviewed observations, labels, and evidence into
separate files. `build_context.py` joins only observations available at decision
time. The evaluation commands compare frozen predictions against independent
recordings and enforce separation between fitting and evaluation data.

Source recordings, creator channel lists, annotation reviews, and generated
reports remain local and are excluded from version control. Supply local paths
explicitly when running these tools; no specific channel or recording is bundled.

`evaluate_video_tactic.py` checks proposed tactics in isolated simulator states.
Build its standalone generator with `zsh rl/build-video-tactics.sh OUTPUT_DIR`.
These experiments do not replace deployed policies or establish general playing
strength.

## Small endgame diagnostic

The [fixed endgame protocol](tools/battle-video/reviews/endgame-protocol-001.json)
separates exact planning, uncertainty about opponent energy, and network fitting.
It enumerates the fast/affordable-charged action tree to a terminal faint against
a fixed contingent coach opponent in 864 zero-shield 1v1 states. Deliberate waits,
switches, shields and general adversarial optimal play are outside its scope.
This is an exhaustive best response within that action space, not minimax.

The search replayed 13,707 battles, covering 3,235 decision nodes and 6,080 terminal
leaves. The coach scored 59.72%; exact best responses scored 60.42%. Six states
admitted a loss-to-win correction; the coach matched the best terminal outcome in
the other 858. A concrete example is low-health Lunatone with 35 energy against
Kecleon at 25% starting HP: Weather Ball wins at all four tested opposing energies;
waiting loses at 40 and 60. The result records all three own HP levels, complete
move sets and exact initial states.

The next stage selects one initial action using equal-weight energy hypotheses
0 and 40, then tests at energies 20 and 60 with coach continuation. It scored
48.61% versus the coach's 52.08%, **failing the fixed gate**. Network fitting was
therefore skipped. A separately labeled post-hoc audit found that all 18 new
losses arose when the training estimates were tied and the selector arbitrarily
chose fast. Strict estimated gains produced three improvements and no new losses.
That subset does not replace the failed aggregate result, and the experiment
does not establish that hidden energy makes the discovered correction unusable.

All 864 trees were independently checked for complete legal branches and correct
terminal maxima. Every unchanged-choice control and best-line replay matched;
repeating the entire native run produced byte-identical trees. All 52 video-tool
tests passed, including rejection of incomplete trees and isolation of held-out
outcomes from network fitting. The
[result, counterexample and tie audit](tools/battle-video/reviews/endgame-result-001.json)
retain the distinction between a demonstrated coach mistake and a failed selector.
No app policy changed and broad training remains stopped.

Reproduce in fresh directories:

```sh
zsh rl/build-video-tactics.sh /private/tmp/new-endgame-engine
tools/battle-video/.venv/bin/python tools/battle-video/evaluate_endgames.py \
  --generator /private/tmp/new-endgame-engine/generate \
  --output tools/battle-video/data/new-endgame-diagnostic
```

The tie-selection correction and fresh-state replication are recorded below.
The original candidate remains recorded as failed.

## Endgame tie correction and bounded learning

The [second protocol](tools/battle-video/reviews/endgame-protocol-002.json) fixes
the selector to retain the coach when estimates tie. It declares different HP and
energy configurations, verifies no overlap with the first experiment's public
or simulator roots, and reserves the middle own-HP value from screening and
network fitting. The six species pairs, native engine and coach remain fixed.

The corrected lookup selector gained three wins with no new losses on its
288-case screening field: 53.125% versus the coach's 52.083%. This passed the
predeclared fit gate. A single 32-unit, two-hidden-layer network was then fitted
with the fixed configuration on 144 public states. It sees own HP/energy, the
opposing HP bar and a pair indicator; hidden opponent energy and the coach's
recommendation are excluded from its inputs. Execution retains the coach unless
the predicted action-value advantage exceeds 0.05.

On the reserved 144-case HP/energy test, the network gained **one win with no new
losses**: 52.083% versus 51.389%. It captured half the lookup reference's two-win
gain and passed the bounded learnability gate declared before scoring. This is a
small positive signal in related synthetic endgames; general playing strength
and full-game improvement remain untested. See the
[result, frozen model hash and six test overrides](tools/battle-video/reviews/endgame-result-002.json).

All 56 video-tool tests passed. All 864 exhaustive trees and their replay controls
were verified; repeating the native run produced byte-identical trees. Flipping
all 576 rows excluded from fitting left the fitted weights bit-identical. The
coach fallback and legal mask were invariant across hidden energies at all 216
public roots. All 120 preserved files from the first experiment remained unchanged.

Reproduce in a fresh results directory using the frozen first-run engine:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/evaluate_endgames.py \
  --generator tools/battle-video/data/endgame-diagnostic-001/engine/generate \
  --inputs tools/battle-video/data/endgame-diagnostic-001/inputs \
  --exclude-results tools/battle-video/data/endgame-diagnostic-001 \
  --protocol tools/battle-video/reviews/endgame-protocol-002.json \
  --output tools/battle-video/data/new-endgame-replication
```

The experimental model is frozen at
`data/endgame-diagnostic-002/diagnostic-network.json` under the video-tool folder.
The separately declared confirmation below keeps these exact weights and
execution threshold. No app policy changed and broad RL training remains stopped.

## Frozen endgame confirmation

The [confirmation protocol](tools/battle-video/reviews/endgame-confirmation-protocol-003.json)
declares 4,200 fresh HP/energy configurations in the same six represented pairs,
including values beyond the fitting range. It fixes the existing model hash and
0.05 execution margin, excludes both earlier public/simulator root sets, and
requires positive paired gain with zero new losses. There is no fitting path in
`confirm_endgame_candidate.py`; choices are projected from public inputs and
written to a hashed decision artifact before scoring.

The frozen model scored 50.786% versus the coach's 50.440%, a **0.345 percentage
point gain**. It improved 19 outcomes and worsened four, so it **failed the fixed
zero-new-loss gate**. The gain remains a small signal in synthetic endgames;
the model is not qualified for promotion. The run performed 56,659 native
replays and retained the exact model bytes.

A labeled post-hoc audit locates the four regressions in three public roots:
two Lunatone–Kecleon roots and one Jumpluff–Shelgon root. In those configurations,
the chosen charged attack never improves upon the coach's fast attack across
the five sampled opposing energies and sometimes loses a previously won battle.
The predicted advantages are erroneous in this field. This gives concrete
regression fixtures for investigating value generalization; it does not establish
dominance at every possible energy or HP and does not replace the failed gate.
See the [confirmation result and regression evidence](tools/battle-video/reviews/endgame-confirmation-result-003.json).

All 61 video-tool tests passed. All 4,200 exhaustive trees, unchanged-choice
controls and best-line replays were verified. The decision contract excludes
hidden energy and outcomes; a full-field canary preserved every selected action.
All 245 preserved files from the earlier experiments and the model hash remained
unchanged. The coach remains deployed and broad training remains stopped.

Reproduce without fitting, using a fresh results directory:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/confirm_endgame_candidate.py \
  --source tools/battle-video/data/endgame-diagnostic-002 \
  --exclude-results tools/battle-video/data/endgame-diagnostic-001 \
  --exclude-results tools/battle-video/data/endgame-diagnostic-002 \
  --output tools/battle-video/data/new-endgame-confirmation
```

## Mechanics-feature endgame experiment (004)

The [protocol](tools/battle-video/reviews/endgame-protocol-004.json) was declared
before fitting. It replaces pair identity with public mechanics that the native
diagnostic now emits per pair (`EndgameDiagnostic` `mechanics`): max HP,
neutral-buff damage, fast energy and turns, charged costs, and guaranteed buffs.
It adds a second head that predicts the worst-case paired delta against the
coach over hidden opponent energy. An override needs a mean advantage above 0.05
and a predicted worst case of at least −0.25. The target field was six directed
pairs of species never seen in development.

The development go/no-go stage, leave-one-matchup-out over experiments 001–003,
**failed**: 5,928 held-out rows, −0.69 pt paired gain, 32 improved and 74 worsened
outcomes. As declared, no final candidate was fitted and the unseen field was
never generated. A post-hoc diagnosis found that only about 2% of public roots
admit a safe, beneficial override even with true targets. The worst-case head
was optimistic by +0.43 on the overrides it chose. See the
[result](tools/battle-video/reviews/endgame-result-004.json) and the regression
fixtures from experiment 003
([fixtures](tools/battle-video/reviews/endgame-regression-fixtures-003.json)).

```sh
cd rl && zsh build-video-tactics.sh /tmp/new-endgame-engine && cd ..
tools/battle-video/.venv/bin/python tools/battle-video/mechanics_endgames.py \
  --engine /tmp/new-endgame-engine --output tools/battle-video/data/new-endgame-mechanics
```

## Credits & license

MIT — see [LICENSE](LICENSE).

- Battle logic, ranking data, and game data come from
  [PvPoke](https://github.com/pvpoke/pvpoke) (MIT, © 2019 pvpoke). PokeParty
  fetches its data files from pvpoke.com at runtime and ports portions of its
  simulation code to Swift.
- PokeParty is an unofficial fan project and is not affiliated with PvPoke,
  Niantic, Nintendo, or The Pokémon Company. Pokémon and Pokémon character
  names are trademarks of Nintendo.
