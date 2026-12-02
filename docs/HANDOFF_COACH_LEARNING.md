# Coach learning handoff

Updated December 1, 2026 (experiment 004 added).

## Objective and current authorization

The user wants a Pokémon GO battle agent that reliably outclasses the existing
coach. They authorized continued research, simulator diagnostics, local training,
and validation. Their latest request was to save this handoff for another agent.
The next proposed experiment below has not been implemented or run. This file
does not authorize app deployment or changing the recorded outcomes of experiments.

Repository: `/Users/carl8382/Projects/Claude/PokeParty`.

## Current state

- The coach remains unchanged; no experimental policy has been deployed.
- Broad RL training is stopped. No research job from this work is still running.
- A small network learned a modest advantage in synthetic endgames. Its aggregate
  gain persisted on a larger fresh field, but it introduced four regressions and
  failed the predeclared zero-new-loss confirmation gate.
- The model, protocols, raw outcomes, failed confirmation, and prior experiments
  are preserved. Do not tune the frozen model or reinterpret the failed gate as a
  success.

## Why we changed approach

Earlier long-running RL, paired-action credit, and limited search experiments did
not establish a stronger agent. The user asked whether expert battle footage
could supply useful lessons. Four videos were extracted and reviewed, but a small
shield-behavior classifier did not improve consistently. That line was stopped;
do not resume classifier iterations or download more footage by default.

Videos now supply tactical hypotheses, not optimal-action labels. Their exact
energy, HP/IVs, hidden backlines, tap times, and turn timing cannot generally be
reconstructed. Later move announcements or outcomes must not leak into inputs.

We then proposed small, exhaustively searchable endgames to distinguish:

1. Whether planning can expose coach mistakes when the simulator state is known.
2. Whether useful choices survive uncertainty about opponent energy.
3. Whether a network can learn the demonstrated improvement on separate states.

## Completed endgame experiments

### Experiment 001: exact reference and selector diagnosis

- 864 zero-shield 1v1 states across six matchup directions.
- Exhaustive best response within the fast/affordable-charged action space against
  a fixed, state-dependent coach opponent. This is not minimax or an optimal
  general Pokémon GO player. Deliberate waiting is excluded.
- 13,707 native replays; all legal branches and terminal maxima were independently
  verified in Python.
- Coach score: 59.722%; exact best-response score: 60.417%.
- Six coach losses could become wins; the coach matched the best terminal outcome
  in the other 858 states.
- A concrete weakness was Lunatone with 35 energy against Kecleon at 25% starting
  HP: immediate Weather Ball won at all four sampled opposing energies, while
  waiting lost at opposing energy 40 and 60.
- The first public selector regressed because it arbitrarily chose a fast attack
  when action-value estimates tied. All 18 new losses followed tied estimates.
  Network fitting was skipped under that experiment's gate.
- Preserve this result as failed. A post-hoc successful subset was not substituted
  for the aggregate outcome.

Evidence:

- `tools/battle-video/reviews/endgame-protocol-001.json`
- `tools/battle-video/reviews/endgame-result-001.json`
- `tools/battle-video/data/endgame-diagnostic-001/`

### Experiment 002: retain coach on ties, then test learnability

- Fixed the selector to retain the coach unless an alternative estimate is
  strictly better, with tolerance `1e-12`.
- Used 864 fresh HP/energy configurations in the same six represented pairs;
  checked both public and simulator root exclusion against experiment 001.
- Boundary own-HP values were used for screening and fitting. The middle own-HP
  value was reserved from the fit/no-fit decision and from fitting.
- Corrected lookup selector: three improved outcomes, zero worsened outcomes in
  288 screening cases; 53.125% versus coach 52.083%.
- One fixed network fit on 144 public states.
- Reserved 144-case HP/energy test: one improved outcome, zero worsened outcomes;
  52.083% versus coach 51.389%.
- Captured half the lookup reference's two-outcome gain, passing the bounded
  learnability gate declared before scoring. This was not an app-promotion gate.
- All 56 tooling tests passed. All 864 trees and replay controls passed. A repeated
  native run produced byte-identical trees. Flipping 576 rows excluded from
  fitting left the fitted parameters bit-identical.

Evidence:

- `tools/battle-video/reviews/endgame-protocol-002.json`
- `tools/battle-video/reviews/endgame-result-002.json`
- `tools/battle-video/data/endgame-diagnostic-002/`

### Experiment 003: frozen-model confirmation

The candidate and execution threshold were frozen before a separately declared
4,200-case field. No fitting occurred. Both earlier public and simulator root
sets were excluded. This is fresh-state confirmation in the same six selected
pairs, not unseen-species or live-game validation.

| Measure | Result |
| --- | ---: |
| Coach score | 50.440476% |
| Candidate score | 50.785714% |
| Paired gain | +0.345238 percentage points |
| Improved outcomes | 19 |
| Worsened outcomes | 4 |
| Model overrides | 160 |
| Distinct public roots | 672 |
| Native replays | 56,659 |
| Exact best-response score | 51.309524% |
| States admitting an exact improvement | 38 |

Scores count a win as 1, a tie as 0.5, and a loss as 0. These are correlated
synthetic configurations, not independent real battles. “Improved outcomes” must
not be relabeled “extra wins”; some improvements can involve a tie.

The positive aggregate gain persisted, but the candidate failed the fixed
zero-new-loss requirement. The coach remains in place. All 61 tooling tests,
4,200 exhaustive tree checks, unchanged-choice controls, and best-line replays
passed. A full-field canary changing hidden energy and outcomes preserved every
selected action. All 245 preserved files from the earlier experiments and the
model hash remained unchanged.

Evidence:

- `tools/battle-video/reviews/endgame-confirmation-protocol-003.json`
- `tools/battle-video/reviews/endgame-confirmation-result-003.json`
- `tools/battle-video/data/endgame-confirmation-003/`

Important raw artifacts in that directory:

- `manifest.json`: hashes, provenance, and frozen decisions before scoring.
- `protocol.json`, `command.json`: exact configuration and native invocation.
- `candidate.json`: unchanged candidate model.
- `trees.json`: exhaustive native trees and first-action continuation outcomes.
- `decisions.json`: frozen choices using only the public input contract.
- `summary.json`, `overrides.json`, `strata.json`: scores and breakdowns.
- `regression-audit.json`: post-hoc diagnosis, not a replacement selection result.
- `freshness.json`, `validation.json`, `python-tests.log`: verification evidence.

## Frozen candidate and execution contract

Model:

```text
tools/battle-video/data/endgame-diagnostic-002/diagnostic-network.json
SHA256: ae22b47bbe83df7d739b7413a1ee9cc3a80b56999d754ddcd866d9022eb5d22a
```

An identical copy is retained as
`tools/battle-video/data/endgame-confirmation-003/candidate.json`.

Architecture and original fit:

- Nine inputs: six fixed pair indicators, own HP fraction, own energy divided by
  100, and the opposing HP bar rounded to tenths.
- Two ReLU hidden layers, 32 units each; three action-value outputs are used.
- Fixed 1,000 epochs, learning rate 0.003, batch 128, seed 12010201.
- Targets are mean first-action terminal scores under subsequent public coach
  continuation at the two fitting energy hypotheses. They are not privileged
  optimal-continuation values.
- No coach recommendation, hidden opponent energy, search result, or outcome is
  a network input.
- A separate execution selector compares predicted legal action values against
  the current public coach recommendation.
- Retain the coach unless predicted advantage exceeds `0.05 + 1e-12`.
- One initial model intervention only; all subsequent actions follow the coach.

Canonical actions: `0 = fast attack`, `1 = charged slot 0`,
`2 = charged slot 1`. Illegal actions are masked.

Pair identity and slot order are part of the model contract:

| Pair | Own | Opponent |
| --- | --- | --- |
| 0 | Lunatone | Kecleon |
| 1 | Kecleon | Lunatone |
| 2 | Shelgon | Jumpluff |
| 3 | Jumpluff | Shelgon |
| 4 | Blastoise | Girafarig |
| 5 | Girafarig | Blastoise |

Moves, optimal-IV convention, fixed coach inputs, and game data are frozen in
the protocols and raw input snapshots. All selected opposing moves are treated
as publicly known. Do not silently substitute new moves, data, or pair encoding.

## Concrete regression diagnosis

All four regressions are charged-slot-0 overrides of a coach fast attack:

| Pair | Own starting HP | Opposing starting HP | Own energy | Opposing energy |
| --- | ---: | ---: | ---: | ---: |
| Lunatone–Kecleon | 26% | 38% | 36 | 30 |
| Lunatone–Kecleon | 34% | 38% | 36 | 30 |
| Jumpluff–Shelgon | 34% | 38% | 45 | 10 |
| Jumpluff–Shelgon | 34% | 38% | 45 | 30 |

These correspond to three public roots; opposing energy is hidden from the
candidate. Actual own HP fractions after integer rounding and exact root states
are retained in the artifacts.

At each of those roots, the chosen charged attack never beats the coach fast
attack across the five sampled opposing energies and sometimes turns a win into
a loss. Thus the predicted advantages are erroneous in this field. This is not
a proof over every possible hidden energy or HP, nor evidence that uncertainty
alone makes improvement impossible.

## Experiment 004: mechanics features, worst-case gate (failed at stage A)

Done after this handoff was first written; steps 1–3 below are now implemented.

- Regression fixtures for the three erroneous roots:
  `tools/battle-video/reviews/endgame-regression-fixtures-003.json` (tested in
  `test_mechanics_endgames.py`).
- `rl/EndgameDiagnostic.swift` now also emits per-pair public `mechanics` (max HP,
  neutral-buff damage, fast energy/turns, charged costs, guaranteed buffs). The
  solver does not read them. They explain every HP transition in 001–003 except
  buffed Girafarig ones. Engine build: `zsh rl/build-video-tactics.sh <new dir>`.
- Protocol `reviews/endgame-protocol-004.json`, declared before fitting: 25
  mechanics features, no pair identity; mean head plus a worst-case paired-delta
  head; override if mean advantage > 0.05 and predicted worst case >= -0.25. Stage
  A is a development go/no-go, leave-one-matchup-out over 001–003. The unseen-pair
  field (Azumarill/Medicham, Registeel/Lanturn, Swampert/Altaria) was to follow.
- Result (`reviews/endgame-result-004.json`, raw `data/endgame-mechanics-004/`):
  Stage A failed. Held-out gain was −0.69 pt, with 32 improved and 74 worsened
  outcomes over 127 override roots. No final candidate was fitted. The unseen field
  was **not generated** and remains available as an untouched test.
- Post-hoc diagnosis (not used for any gate): only 21 of 1,068 development public
  roots (~2%) admit a safe, beneficial override even with true targets. 113 of the
  127 overrides had no true gain, and the worst-case head was optimistic by +0.43
  on chosen overrides. Mostly it replaced a correct coach charged throw with a fast
  attack.

Interpretation: in these first-action 1v1 endgames the coach is near the
best-response ceiling (003: 50.4% vs 51.3% exact), and the rare gains do not
transfer across matchups through these features. Learning a first-action
override here looks like a poor use of effort. A more promising direction is
runtime search: a small public-belief solve over hidden opponent energy, which
the 002 lookup selector approximated with zero screening regressions. It would
need its own declared protocol. The bigger headroom is likely outside zero-shield
1v1 endgames (shields, switches, 3v3 resource play).

## Next work: original proposal (steps 1–3 done in experiment 004)

1. Turn the three erroneous public roots into durable regression fixtures using
   their legal actions, predicted values, and native continuation outcomes.
2. Investigate action-value representation and generalization. The current
   network must infer mechanics from pair identity and only three resource
   features. A proposed next experiment is to add public-information features
   describing move costs, damage estimates, fast-move duration, and survival/KO
   margins. This is a hypothesis to test, not an established fix.
3. Declare one revised experiment before fitting: features, training budget,
   execution threshold, new reserved field, acceptance criteria, and stopping
   rule. Keep previous protocols and outcomes unchanged.
4. Fit and freeze one revised candidate. Experiments 001–003 are now development
   evidence and must not be presented as untouched confirmation. Do not tune a
   margin or select a replacement candidate against experiment 003.
5. Evaluate on a separately declared fresh field, reporting gains and regressions
   together. Broad training or deployment requires stronger evidence than these
   narrow endgames.

The existing no-new-loss gate failed. Do not retroactively relax it. Any future
change in the evaluation objective must be explicit before new results, rather
than silently moving a threshold after seeing a score.

## Implementation entry points

- `rl/EndgameDiagnostic.swift`: exhaustively replays every own fast/charged choice
  against the fixed contingent coach opponent; checks replayed state prefixes,
  unchanged actions, and best complete scripts. No partial/cutoff solution is
  accepted as exact.
- `rl/BeliefSwitchLab.swift`, `rl/PublicChampionPilot.swift`: public-information
  coach adapter and policy installation. Do not expose hidden simulator state
  to deployed decision inputs.
- `rl/build-video-tactics.sh`: builds an isolated research executable. Injects
  dispatch into a copied `main.swift`; preserves ordinary `rl/generate` and
  `rl/main.swift`.
- `tools/battle-video/evaluate_endgames.py`: independent tree verification,
  public grouping, fixed network fitting, conservative action selection, and
  fresh-root exclusion. Legacy experiment 001 behavior remains available through
  its original protocol; corrected behavior is protocol-controlled.
- `tools/battle-video/confirm_endgame_candidate.py`: frozen-model confirmation;
  contains no fitting path. Enforces public input projection and freezes decisions
  before scoring.
- `tools/battle-video/test_endgames.py`,
  `tools/battle-video/test_endgame_confirmation.py`: regression, legality,
  completeness, exclusion, and data-isolation tests.
- `README.md`: research summaries and reproduction commands near the end.

## Commands and workspace constraints

Use the video tooling's Python 3.14 virtual environment. System Python 3.15 is
incompatible with some installed dependencies.

```sh
tools/battle-video/.venv/bin/python -m unittest discover \
  -s tools/battle-video -p 'test_*.py'
```

Last result: 61 tests passed. No app or core physics changed during the most recent
confirmation; it reused the frozen executable and inputs.

To reproduce the frozen confirmation without fitting, choose a fresh output
directory:

```sh
tools/battle-video/.venv/bin/python tools/battle-video/confirm_endgame_candidate.py \
  --source tools/battle-video/data/endgame-diagnostic-002 \
  --exclude-results tools/battle-video/data/endgame-diagnostic-001 \
  --exclude-results tools/battle-video/data/endgame-diagnostic-002 \
  --output tools/battle-video/data/new-endgame-confirmation
```

Routine reproduction is unnecessary before continuing: it has already passed
the recorded checks. Run further checks when new changes or unresolved concerns
justify them.

- The workspace contains extensive unrelated staged and unstaged app/RL changes.
  Preserve them. No commit or cleanup was requested.
- `rl/runs` is a symlink outside the writable workspace; read only, never mutate.
- `tools/battle-video/data/`, its virtual environment, and caches are Git-ignored.
  Raw artifacts and the frozen weights exist locally; tracked review JSON files
  carry durable protocols, summaries, and hashes. Do not assume raw artifacts are
  included in a checkout elsewhere.
- Use new result directories; do not overwrite completed experiments.
- No background training, extra video downloads, or app policy promotion is
  needed to begin the next diagnostic.
- Do not dump large one-line policy JSON files. Read selected fields with Python.
- For actual Xcode/app changes, prefer Xcode tools and the required build checks.
  The present work is isolated research tooling.
