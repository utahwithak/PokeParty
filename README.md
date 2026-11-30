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

## Credits & license

MIT — see [LICENSE](LICENSE).

- Battle logic, ranking data, and game data come from
  [PvPoke](https://github.com/pvpoke/pvpoke) (MIT, © 2019 pvpoke). PokeParty
  fetches its data files from pvpoke.com at runtime and ports portions of its
  simulation code to Swift.
- PokeParty is an unofficial fan project and is not affiliated with PvPoke,
  Niantic, Nintendo, or The Pokémon Company. Pokémon and Pokémon character
  names are trademarks of Nintendo.
