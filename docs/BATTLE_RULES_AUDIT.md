# Battle rules and policy coverage audit

Audited and corrected November 30, 2026. The four reproduced discrepancies below
are fixed under rules version `gbl-2026-turns-v2`. The initial findings are retained
as a historical record. These fixes do not certify every live-game mechanic.

## Corrections and fresh training

- Charged inputs start on the next turn; due charged attacks resolve before fast
  damage leaking through their sequence. Fainting before that start cancels input.
- Fast damage and energy resolve at the end of the appropriate turn. Pending fast
  and charged actions survive segment boundaries without overlapping new actions.
- Voluntary switching uses a 45-second cooldown and is offered to supplied policies
  on every legal turn. Staying does not end a segment or suppress later choices.
- Pending opponent fast attacks land on the incoming Pokémon and can knock it out;
  the real swap path resolves the faint instead of clamping HP to one.
- Simultaneous supplied switch policies decide before reacting to the other swap.

The conformance fixtures now use ordinary assertions, with no known-issue wrappers.
The full Swift suite passes 91 tests, including durations 1–5, energy caps, holds,
both charged costs, shields, switch costs, per-turn decisions, carried actions,
lethal ordering, and higher-Attack CMP. Forty Python checks and the Xcode app build
also passed. A small complete training round had zero replay-prefix mismatches.

Fresh training completed separately from the historical data; all three candidates
were rejected. See [results](RULES_V2_RESULTS.md) and
[RULES_V2_TRAINING.md](RULES_V2_TRAINING.md) for artifacts and controls. New models,
packets and datasets carry the rule version; incompatible runs cannot be resumed.
Research timer features now use 45 seconds. Historical bundled model features
retain their original encoding, and no newly trained model has been deployed.

Remaining limits include deterministic chance buffs and equal-Attack CMP, the
240-second battle-clock convention, and validation against recorded live games.

## Initial rule checks (before corrections)

The primary mechanics reference is Pokémon GO's
[2026 battle-system specification](https://pokemongo.com/news/pvp-updates2026).
The published switch-timer reference is the
[Precious Paths GBL update](https://pokemongo.com/news/go-battle-league-precious-paths).
The later [Twilight Trails update](https://pokemongo.com/news/go-battle-league-twilight-trails)
does not specify a replacement switch timer. The 45-second expectation therefore
uses the last explicit official value found, rather than an observed live timer.

| Check | Observed result | Status |
| --- | --- | --- |
| Fast attack durations, 1–5 turns | Energy awarded after the configured number of 500 ms steps | Pass |
| Energy ceiling | Energy stays at or below 100 | Pass |
| Charged move choices and costs | Either charged move can be selected and its cost is debited | Pass |
| Shield consumption | One shield consumed by a shielded hit | Pass |
| Hold/farm capability | Holding an affordable charged move allows further fast attacks and energy gain | Pass |
| Voluntary switch capability | A supplied policy can choose a living backup; quick-swap cost is one turn | Pass |
| Charged attack start | First input resolves on turn 1, rather than starting on the next turn | Known discrepancy |
| Lethal fast versus charged attack | The fixture's charged attack is cancelled after lethal same-turn fast damage | Known discrepancy |
| Switch cooldown | 30,000 ms, rather than the published 45,000 ms baseline | Configuration discrepancy |
| Fast damage carried across a swap | Helper clamps the recipient to 1 HP instead of resolving a faint | Known approximation |

The charged-start and lethal-fast results conflict with the published ordering
rules. The swap-boundary helper explicitly documents its nonlethal approximation.
Replacing its clamp with zero alone would be incorrect: zero is also used as an
uninitialized/full-HP sentinel, and the orchestrator must resolve the faint and
replacement before resuming.

The 30-second cooldown is intentional in the existing source comment (“per
project spec”). It was left intact for this verification. Both the training and
app feature encoders also normalize timer values by 30,000, so adopting current
rules requires a versioned dataset/model migration, not merely changing a constant.

These fixtures do **not** certify every mechanic. Full charged/fast ordering,
CMP ties, stat effects, swap queues during fast moves, timeout accounting, random
buff outcomes and correspondence with real recordings remain to be checked.
The engine currently uses a 240-second battle limit; this audit does not certify
that value against the current live match clock. Its deterministic probabilistic
buff approximation also needs to be distinguished from real chance outcomes.

## Initial action opportunities and strategies

Legal capabilities and a policy's choices are separate checks. The simulator
can hold and select either charged move, so farming and bait-like throws are
representable. Baiting is not a separate action: it requires choosing a cheaper
move in a suitable shield/energy situation. A move alone does not prove intent.

The joint training path enables voluntary switching, but its switch hook is
called at selected segment boundaries, timer/energy heuristic interruptions and
forced replacements. It is not consulted on every otherwise legal turn. A
synthetic long battle with an available backup produced more than 100 throw
decisions and just one voluntary-switch decision when the hook kept staying.
This limits the strategies that the learner can discover.

The separate `ThreeVThreeBattle.farming` window mechanism defaults to false and
is not enabled by `PublicBattleAgent.run`. This does not prohibit fast farming:
the policy's hold action can still bank energy while charged moves are ready.

## Historical measured action use

`rl/audit_policy_actions.py` played both policies on the same 32-game simulator
field: four pairings, both sides and four opponent styles, seed 4,000,099. Inputs,
commands and raw episodes are retained in the temporary audit directories. Only
decisions with multiple legal choices appear in the transition counts.

| Action measurement | Bundled research net | Public coach |
| --- | --- | --- |
| Throw decisions | 240 | 495 |
| Hold while a charged move is affordable | 0 | 272 |
| Charged move selected | 240 | 223 |
| Cheaper move selected with expensive move ready and enemy shields | 4 | 27 |
| Shield selected / shield decisions | 64 / 64 | 60 / 157 |
| Voluntary switch selected / offered decisions | 150 / 151 | 85 / 185 |
| Forced replacements selected / choices | 30 / 30 | 28 / 28 |

The bundled net shows collapsed preferences in this sample: always throwing,
always shielding, and almost always switching when asked. The coach makes a
broader range of choices in the same simulator. This supports investigating the
learned policy and its action opportunities alongside the rule failures. The
sample does not establish good strategy, nor reproduce a particular live HUD
session. Its almost-always-switch behavior also means that a HUD showing no
switches needs a separate trace of observation, decision scheduling and display.

Saved reports:

- [Bundled net](bundled-policy-actions-001.json); raw episodes:
  `/private/tmp/pokeparty-policy-actions-001`.
- [Public coach](coach-policy-actions-001.json); raw episodes:
  `/private/tmp/pokeparty-coach-actions-001`.

## Reproducing the checks

Run the corrected conformance fixtures (all expectations must pass):

```sh
swift test --disable-sandbox --package-path Core --filter BattleRulesConformanceTests
```

The original audit reproduced four failures. Those expectations are now ordinary
assertions; the former `POKEPARTY_STRICT_RULES` toggle is no longer needed.

Action measurement, using the isolated diagnostic executable built for this audit:

```sh
rl/venv/bin/python rl/audit_policy_actions.py rl/runs/coach-iteration-001 \
  --policy Core/Sources/BattleCore/Resources/battle_agent_policy.json \
  --generator /private/tmp/pokeparty-throw-engine/generate \
  --output /private/tmp/pokeparty-policy-actions-new --field 4
```

For the public-coach control, use `round-000.json` from the coach run and add
`--coach --hints`. These commands measure behavior, not training or deployment.

## Historical effect on the training work

The [throw-label audit](throw-replay-audit-001.json) and replay-label integration
checks still demonstrate consistency and label-source differences within this
simulator. They do not establish correct play under live-game rules.

The new 4,000-game replay-label experiment was interrupted during exact-replay
collection, before fitting or selecting a candidate. Its
[manifest](replay-throws-experiment-001.json) records `stopped_for_rules_audit`.
The original run's state hash is unchanged; no app policy was promoted. This
stopped only the experiment started in this conversation, not other existing
background jobs.

The versioned corrections, per-turn switch opportunities, controlled fixtures
and fresh training are now implemented. Recorded-game comparisons remain future
validation before claiming live-game fidelity.
