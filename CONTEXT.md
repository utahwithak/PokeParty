# PokeParty — Project Context

Orientation doc for AI assistants and new contributors. Keep this current when
architecture or major features change.

## What it is

PokeParty is a SwiftUI app (macOS/iOS) for **Pokémon GO PvP**. It ingests
[PvPoke](https://pvpoke.com)'s gamemaster and ranking data, lists Pokémon by
competitive viability per league/cup, and runs a **1v1 battle simulator** so
users can test movesets and shield scenarios against the meta. It also has an
**IV rank checker** that finds a specific IV spread's rank within a league.

## Data flow

1. **Source** — `DataService` (an `actor`) fetches PvPoke JSON from
   `pvpoke.com/data/` (`gamemaster.json`, `rankings-{cp}.json`). Persistently
   cached via SwiftData with a 7-day freshness window + ETag revalidation.
   `LoadPolicy`: `.cache` (no network), `.revalidate` (ETag check), `.reload`.
2. **Store** — `RankingsStore` (`@Observable`) is the central state: loaded
   gamemaster (`pokemonById`, `movesById`, `allPokemon`), available formats, and
   ranked entries for the current format (cached per-format for instant switch).
3. **Views** read from `RankingsStore` / `RankCheckerModel`.

## Navigation (ContentView)

Three-column layout:
- **Sidebar** — `LeagueSidebar`, selection is `.format(RankingFormat)` or `.rankChecker`.
- **Content** — format → `RankingsListView` (searchable ranked list); rankChecker → `RankCheckerInputView`.
- **Detail** — format → `PokemonDetailView`; rankChecker → `RankCheckerResultsView`.

## Key types

| Type | Role |
| --- | --- |
| `RankingsStore` (@Observable) | Central state. `load(policy:)`, `move(id:) -> Move?`, `pokemon(for:) -> Pokemon?`, `simulateMatchups(for:fastMoveId:chargedMoveIds:yourShields:opponentShields:...)` (async, parallel 1v1s), `format` (setter auto-reloads), rank lookups (`rankBySpeciesId`, `name(forSpeciesId:)`). |
| `RankCheckerModel` (@Observable) | IV-checker inputs: searchText, selectedSpeciesId, levelCap, IVs (atk/def/hp clamped 0–15). |
| `DataService` (actor) | PvPoke fetch + cache. `gameMaster(policy:)`, `rankings(for:policy:)`. |
| `RankingFormat` | League/cup: title, cup ("all" = core league), cp cap, tint, etc. |
| `RankingEntry` | A Pokémon in a ranking: speciesId, rating (0–1000), score (0–100), `moveset` (3 move IDs: [fast, charged1, charged2]), `matchups`/`counters` ([Matchup]), stats. `Matchup`: opponent, rating (500 = even), isFavorable. |
| `Move` | fast vs charged distinguished by `energy == 0` (`isFast`). Fast: `energyGain`, `turns` (optional; falls back to `cooldown/500`). Charged: `energy` cost, `power`. |
| `Battle` / `MatchupSimulator` | Deterministic turn-based engine ported from PvPoke's Battle.js (energy/cooldown, shields, buffs, type effectiveness, special cases like Mimikyu Disguise). `MatchupSimulator` optimizes IVs at the CP cap, builds `BattlePokemon`, runs the battle, returns 0–1000 ratings. Matchups parallelized via TaskGroup. |

## PokemonDetailView (moveset + simulator)

Recently reworked. Notable structure:
- **Moveset section** — `MoveSelectorRow` per slot (Fast / Charged / Charged).
  Each row is an editable menu (`@State fastMoveId`, `charged1Id`, `charged2Id`,
  seeded from `entry.moveset`). Menu options flag the PvPoke `(Recommended)`
  move and show per-option numbers: fast → `N turns · DPS · EPS`,
  charged → `PWR · DPE`. Selected move gets a checkmark. Second charged slot
  offers **None** (`""`).
- Each row shows stat chips: PWR / NRG / TURNS (fast) or PWR / NRG / **COUNT** (charged).
  **COUNT** = fast moves needed to fire the charged move on each of the next 5
  throws, carrying leftover energy between throws. Renders `"Straight N"` when
  all 5 are equal, else a dashed series like `"5 - 4 - 4 - 4 - 4"`. Uses the
  *selected* fast move's `energyGain`, so it stays in sync.
- **Battle Simulator section** — shields + "Simulate vs Entire Meta" button.
  Changing any move/shield clears cached `simulated` results (via `onChange`),
  so the user re-runs. Uses menu-style (not segmented) pickers in Lists to avoid
  macOS AttributeGraph cycles — see inline comments before touching those.

## Simulation boundaries

- `Core/Package.swift` defines one local package, `PokePartyCore`, with separate modules.
  It sits in `Core/` because Xcode watches a local package's whole folder; keep
  training output and recordings outside `Core/` or Xcode re-resolves constantly.
  `Core/Sources/BattleCore` owns domain models, IV
  math, 1v1/3v3 mechanics, shield search, and policy inference. Its resources
  belong to the package, not `Bundle.main`. The app imports `BattleCore`;
  `battle-bench` is a SwiftPM executable consuming the same module.
- `MatchupScenarioSolver` owns the 1v1 simulator's complete 3×3 shield-scenario
  grid. It consumes prepared combatants, stats, and moves; it has no view or
  store dependencies. `MatchupModel` owns selection, scheduling, and presentation.
- Cancellable computation launched off an actor uses `runDetached`, which
  forwards the caller's cancellation to its worker. Workers cooperate at
  simulation boundaries; callers still check cancellation before publishing.
  Independent persistence tasks may intentionally outlive their caller.
- `Core/Sources/BattleObservation` owns the Codable snapshot and HUD values shared
  by transport, recordings, readers, and trackers. It depends only on Foundation.
  Text parsers and pixel readers stay in the app; the replay CLI uses the same
  outcome type instead of a stub.
- `Core/Sources/BattleTracking` owns HP, energy, shields, switch timers, and roster/switch
  state, depending on `BattleObservation` and `BattleCore`. Screen tap coordinates
  stay in the app. `PokemonNameMatching` and party-slot interpretation live in
  `BattleObservation`; neither requires trackers or screen readers.
- `BattleSituation.swift` defines the observation-to-advice contract independently
  of `ShadowBattler`. The tracker produces it; `BattleAdvisor` consumes it and returns
  standalone shield, switch, and throw advice values. The advisor uses shared
  observation matching directly, without depending on tracker matching helpers.
- Recorded HUD sessions save Codable decision states and driver input events to
  `decisions.jsonl`. `rl/train_battler.py` runs isolated throw-policy improvement
  rounds with roster-disjoint evaluation and versioned reports. See
  `docs/PLAN_battle_training_loop.md` for operation and remaining feedback work.
- `rl/battle_training_loop.py` runs a bounded sequence of larger curricula,
  requires fresh confirmation before retaining an offline champion, and records
  its progress in `loop.json`. It never replaces the app's policy weights.
- `rl/autonomous_battle_training.py` is a separate outcome-only joint PPO league.
  `PublicBattleAgent.swift` learns throw/hold, shield and switch actions together
  from legal actions and terminal results, without planner labels or `base_*`
  action hints. `public_battle_ppo.py` implements masked PPO, a value baseline,
  entropy exploration, gradient/KL limits and exact optimizer/RNG checkpoints.
  Training losses automatically rebalance a mixture of fixed, self-play and
  historical opponents; held-out outcomes only select a research champion.
  Rejected checkpoints keep training. Each round adds fresh training rosters and
  independently screens/confirms checkpoints on new excluded fields. Native
  engine, inputs, policies, commands and source versions are captured; `--resume`
  continues committed rounds or retries a partial round. `league.json` records
  progress, sampler scores and acceptance. This never writes live app resources.
  `autonomous-battle-learning-001` completed 40 rounds / 20,480 games /
  356,285 decisions and 4,233 optimizer updates before the background continuation.
  Round 1 passes fresh confirmation versus the untrained network; rounds 2–40 keep
  learning but fail to replace it. The retained research champion is round
  1 (only 20% versus projected champion on its confirmation fields). Training is
  stochastic, current selection is greedy; changing training rewards are not
  a controlled skill estimate. The round-9–24 continuation adds 8,192 games /
  138,492 decisions; best screening gain is +1.04 points, below the gate.
  All 384 training rosters are disjoint from 204 held-out rosters; optimizer
  continuity and frozen artifact hashes verify. All 135 Python tests and 12
  native audits pass on the unchanged training code.
- `rl/background_battle_training.py` runs the frozen learner detached from this
  chat, one checkpointed round at a time. The requested budget is interpreted as
  2,000 additional rounds from round 40 (target 2040, 1,024,000 training games),
  including a one-round detached pilot. Consult the league's `background/job.json`
  for actual progress and its log path. Two workers, reduced process priority,
  macOS idle-sleep inhibition and a 20 GiB disk reserve bound the local job.
  `status`, `stop` (finish current round), and `resume` preserve optimizer state.
  No automatic restart after reboot. The only captured trainer change raises the
  round cap from 100 to 10000; `trainerMigrations` preserves the original source
  and manifest. All 143 Python tests pass. The consumed round-24 sampled-action
  diagnostic scores 39.97% versus 32.62% for the retained champion (+7.36 points);
  this is diagnostic evidence, not fresh confirmation or app promotion.
- Storage recovery (2026-11-30): round 957 is committed (489,984 training games,
  7,961,981 decisions); newer research champions passed at rounds 271, 338, 643,
  717, 802 and 951. A termination signal interrupted round 958. The background
  runner records recovery of the stale running manifest, then retries cached
  commands from that round. Resumed job `ff129951a93d4a9386c67d684574f4de` targets
  round 2040. `battle_storage.py` losslessly archives completed round artifact
  directories, verifies every member against SHA-256 before removing originals,
  and leaves policies, optimizers and top-level training summaries accessible.
  Archives and file-hash indexes live in each completed round; restore with
  `tar -xzf battle-artifacts.tar.gz` from that round directory before raw replay
  audits. Automatic compression now follows each newly committed round.
  Historical rounds through 957 are compressed by a separate detached worker;
  its progress is `background/storage-maintenance/status.json`.
  Time Machine local snapshots were retaining removed blocks; authorized
  `tmutil thinlocalsnapshots / 60000000000 2` completed, raising available space
  from about 18 to 61 GiB. Current files and external backups are preserved.
  All 145 Python tests pass, including exact archive roundtrip and refusal to
  remove modified artifacts during cleanup retry.
- `BattleCore.PublicBattleNet` runs the autonomous league's research champion (round 951) outside the CLI:
  a parity-verified port of the agent's features (frozen species/move codes and ranked prior in
  `battle_agent_catalog.json`). `BattleAdvisor.netCall` builds its observation from `BattleSituation`
  (opponent-style memory from `publicEvents`); `ShadowBattler` records its call beside every coach call
  and the replay report prints "Net vs coach". Great League only; shown in the HUD, never acted on.
  On 85 recordings it always throws, shields and switches (shield 53%, switch 14% agreement).
- `rl/review_battler.py` exports paired regression matchups and verifies their
  replay outcomes against captured data/models. The practice replay CLI's
  `--decision-trace` option reconstructs observations from older recordings,
  excluding end-of-recording opponent knowledge and preserving unknowns.
- `OpponentTracker.snapshot()` / `restore(_:)` preserve versioned public
  inference memory for offline rollout continuation, including bench energy,
  running phase and pending evidence. Restore keeps the destination's catalog
  and damage/effect callbacks; continue the original clock origin. The passive
  `rl/audit_public_tracker.py --restore-check` verifies restored observers
  against uninterrupted archived replays. Research-only `--belief-prior tracked`
  samples coupled fast/energy hypotheses for the learner, with restored rollout
  memory and fixed opponent/reference policies; `tracked-energy` conditions on
  the reference fast move. Public identities are synchronized at switch hooks
  before capturing memory, since the next simulator field event can arrive later.
  `--belief-continuation mixture` uses a public style prior, never the actual
  opponent style. The corrected five-candidate development comparison improved
  mean scores but all candidates failed style gates; the research reference and
  deployed policies remain unchanged. `rl/probe_search_comparison.py` isolates
  first differing actions against the captured reference search for diagnostics.
- `rl/PublicOpponentStyle.swift` records public charge timing, revealed move
  choices and visible shield/field changes. It never receives a simulator style
  label. `rl/learn_opponent_style.py` collects separate train/validation rosters;
  `rl/train_opponent_style.py` fits a temperature-scaled four-class model with
  episode-weighted validation. Relative move cost/power uses frozen public ranked
  moves, including a just-revealed move, never the true unrevealed moveset.
  `--belief-continuation adaptive --belief-style-model PATH` samples opponent
  continuations from these learned probabilities. No behavior evidence means
  the original uniform style mixture. This is research CLI code, not live HUD
  integration or a change to app policy resources.
  Fresh randomized-lead confirmation (`adaptive-style-confirmation-001`, 1,792
  comparisons) improves mean score by 2.90 points but fails the unchanged gate
  against champion-like opponents (−3.57 points). No promotion. The matched
  development ablation attributes only +0.78 points to learned probabilities
  beyond identical uniform resampling; see the training plan for all results.
  Follow-up champion regression probes find seven of eight first differences
  before behavior evidence. `adaptive-evidence` (reference until evidence)
  trails unchanged adaptive in development; `adaptive-guarded` (reference-value
  veto on identical public worlds) scores −0.39 points versus reference and
  fails development. Neither consumes fresh confirmation teams or is promoted.
  Expanded native audits pass all 12 cases; 126 Python tests pass. Next research
  question: decision-value learning across styles with matched continuations.
- `CoachingTasks` owns one task per advice kind. Stop, restart, and battle transitions
  invalidate pending work; publication checks both session and request identity.
  `SwitchTracker.battleNumber` detects explicit and inferred rematches. `ShadowBattler`
  clears pending-advice latches before requesting advice for a new battle.
  Endgame search checks cancellation at search boundaries; rollouts check between
  batches. Cancelled computations cannot publish results.
- Keep UI state on `MainActor`; package targets have no default actor isolation.
  Transfer Sendable values to explicit background computation, and keep simulation
  configuration per instance (including `ThreeVThreeBattle.ratesCarriedState`).
- Live capture uses `LiveBattleFrameReader` and a separate text-worker actor;
  synchronous `BattleFrameReader` instances are non-Sendable and owned by replay
  or one live actor. The main-actor `ShadowReader` admits one frame at a time,
  publishes screen coordinates before reader callbacks, and rejects results after
  stop. The iOS stream uses a newest-only image channel and session generations.
- Optimizer memo shards and pruning thresholds are actors. Capture a conservative
  threshold per candidate and run simulations outside those actors. Advice
  rollouts return indexed task results; only their parent mutates result arrays.
- `FormPrintGallery` is a Sendable value with immutable thresholds. Give each
  session `FormGalleryStore.snapshot()`; commit pending labels, then merge its
  new learning through the main-actor store on stop or normal completion.
- `zsh scripts/check-concurrency.sh` enforces the protected source boundary and
  checks that mutable simulation instances remain non-Sendable. CI also builds
  the Swift 6 benchmark and runs the package tests. The offline RL generator's
  legacy parallel code remains outside this boundary.
- Run `swift test --package-path Core` for core tests and the Xcode `PokePartyTests` target for app
  integration tests. Neither suite replaces the other.

## Conventions

- SwiftUI + Swift concurrency (async/await); **no Combine**. 4-space indent.
- Prefer `xcode-tools` MCP commands (XcodeRead/Write/Grep, BuildProject,
  XcodeRefreshCodeIssuesInFile) over shell.
- Testing framework for unit tests, XCUIAutomation for UI tests.
