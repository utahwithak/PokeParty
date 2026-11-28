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

- `Package.swift` defines one local package, `PokePartyCore`, with separate modules.
  `Sources/BattleCore` owns domain models, IV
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
- `Sources/BattleObservation` owns the Codable snapshot and HUD values shared
  by transport, recordings, readers, and trackers. It depends only on Foundation.
  Text parsers and pixel readers stay in the app; the replay CLI uses the same
  outcome type instead of a stub.
- `Sources/BattleTracking` owns HP, energy, shields, switch timers, and roster/switch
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
- `rl/review_battler.py` exports paired regression matchups and verifies their
  replay outcomes against captured data/models. The practice replay CLI's
  `--decision-trace` option reconstructs observations from older recordings,
  excluding end-of-recording opponent knowledge and preserving unknowns.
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
- Run `swift test` for core tests and the Xcode `PokePartyTests` target for app
  integration tests. Neither suite replaces the other.

## Conventions

- SwiftUI + Swift concurrency (async/await); **no Combine**. 4-space indent.
- Prefer `xcode-tools` MCP commands (XcodeRead/Write/Grep, BuildProject,
  XcodeRefreshCodeIssuesInFile) over shell.
- Testing framework for unit tests, XCUIAutomation for UI tests.
