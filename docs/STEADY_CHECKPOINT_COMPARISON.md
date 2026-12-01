# Steady checkpoint comparison and battle diagnosis

Completed November 30, 2026. The fixed-field comparison, reserved-roster test,
and controlled action replays are complete. No training was resumed and no model
was promoted or deployed.

**Steady improved over training, but the evidence points mainly to more reliable
following of the coach rather than a new preferred strategy.** Generation 40 is
the best measured checkpoint. It did not establish superiority over the coach.

## Common-field learning curve

Each checkpoint and the coach played exactly the same 2,000 games: 250 pairings,
both seats, and balanced/pressure/patient/champion opponents. Policies were
sampled as in training. Scores assign half credit to draws. The coach scored
68.375% on this field. Initial state (generation zero) provides context; the
nominee was chosen only among generations 10–40.

| Generation | Steady score | Difference from coach |
| --- | --- | --- |
| 0 | 61.850% | -6.525 pp |
| 10 | 64.850% | -3.525 pp |
| 15 | 64.425% | -3.950 pp |
| 20 | 65.175% | -3.200 pp |
| 25 | 65.000% | -3.375 pp |
| 30 | 65.550% | -2.825 pp |
| 35 | 66.400% | -1.975 pp |
| 40 | 66.950% | -1.425 pp |

The strongest checkpoint was generation 40, selected before the external scores
were opened. The improvement from generation 30 through 40 is visible on the
same field; this does not prove that further training will continue to help.
The generation-40 paired matchup bootstrap interval for its difference was
-2.975 to +0.150 percentage points. It includes zero. These intervals are
selection diagnostics, not a correction for testing multiple checkpoints.

## Reserved-roster result

One locked nominee, generation 40, played 2,000 additional paired games against
the coach on 256 newly constructed roster combinations. Generation 40 scored
67.125%; the coach scored 67.700%, a difference of -0.575 percentage points.
The descriptive paired matchup interval was -1.725 to +0.550 points.
This does not establish a win over the coach.

The roster triples exclude 32,035 roster keys found in the recorded source
training/evaluation banks and input team files, treating order and shadow
variants as the same roster. Individual species and moves are familiar. Older
teacher-model exposure is not completely recorded, so these are unused relative
to the audited sources, not a guarantee about every historical model. Pairings
share rosters; the matchup bootstrap does not model all such dependence.

## What the policy actually learned

A supplementary, unselected diagnostic used generation 40's highest-probability
legal action instead of sampling. It produced the same score as the coach in
every one of the 2,000 common-field games, including the same per-style results.
This diagnostic was not used to choose the external-test nominee.

In 24 selected battles where sampled Steady and the coach obtained different
results (12 better, 12 worse), there were 945 recorded multi-choice decisions:

- The sampled policy differed from the coach 31 times.
- Its highest-probability action differed from the coach zero times.
- Eighteen reviewed battles had one differing choice, five had two, and one had
  three. This case series does not demonstrate a learned coordinated strategy.

An additional input-sensitivity check held public-state features constant and
changed the coach-recommendation feature to another legal action. The network's
highest-probability action followed the altered recommendation in all 1,386
probes. These altered hints are off-distribution; this is evidence of dependence
on that input, not a performance test.

Together, these measurements suggest a coach-following shortcut: the learner is
largely reducing sampling mistakes around the teacher recommendation. They do
not prove its behavior on every possible state.

## Controlled battle review

The case series is selected by outcome disagreement and spans four styles.
Each selected trajectory was reproduced with an isolated audit executable. For
each chosen differing decision, forcing its original action reproduced the full
recorded trajectory. Replacing it with the coach's choice preserved every
recorded pre-choice state/action and kept subsequent random draws aligned.
The learner controlled the remaining game. All 31 intervention checks passed.
The full case series was checked against the original frozen executable.

| Decision type | Probes | Coach substitution helped | Hurt | Unchanged |
| --- | --- | --- | --- | --- |
| Throw/hold | 16 | 7 | 2 | 7 |
| Shield | 6 | 3 | 2 | 1 |
| Switch | 9 | 3 | 2 | 4 |

These are specific saved states and seeds, not unbiased estimates of head quality.
Examples show that the coach is beatable in particular situations:

- Case 29: Shadow Marowak versus Shadow Alolan Sandslash. Steady shielded where
  the coach declined. Steady won; substituting the coach's decline caused a loss.
- Case 285: Galarian Corsola at 50 energy versus Shadow Feraligatr. Steady threw
  Power Gem where the coach held. Replacing the throw with the coach's hold
  changed Steady's win to a loss.

Other sampled alternatives clearly hurt:

- Case 276: Medicham at 54 energy versus Wigglytuff. Replacing an Ice Punch with
  the coach's hold changed a loss into a win.
- Case 236: Shadow Shelgon versus Annihilape. Replacing Steady's switch with the
  coach's stay changed a loss into a win.

All 13 probes in the selected losing cases improved the outcome when restored
to the coach choice. In winning cases, six coach substitutions destroyed the
win and twelve left it unchanged. Unchanged terminal scores do not prove an
action harmless or establish a coordinated sequence. Baiting intent cannot be
inferred from the chosen move alone.

## Recommended next experiment

Preserve generation 40 and its optimizer. Do not reset the learners, but do not
blindly extend all three profiles: the main unresolved issue is learning to
prefer the beneficial deviations, rather than merely sampling them occasionally.

Use fresh, own-policy rollout states and paired alternative-action outcomes to
improve credit assignment, retaining the learner's own continuation. Compare
that method against unchanged PPO, and include a controlled state-only learner
without the direct coach recommendation feature. Keep development checkpoints
separate from promotion, and reserve new final-test rosters after any tuning.
The reviewed cases are diagnostic evidence, not enough data to train a reliable
replacement or hard-code matchup rules.

## Artifacts and implementation checks

24,000 scored evaluation games were completed, plus case replays. Fifty-five
Python checks passed. The native audit executable compiled and passed an
eight-game preliminary parity/control check, followed by all selected-case
controls. Battle physics were not changed for this analysis. The research CLI
now accepts `--agent-force-choices` for audited substitutions; stochastic no-op
forcing consumes its original draw so it cannot shift later random choices.
It cannot be combined with branch collection.

- Machine-readable summary: [steady-checkpoint-comparison-001.json](steady-checkpoint-comparison-001.json).
- Full comparison, frozen policies, fields, nomination and paired scores:
  `rl/experiments/steady-checkpoint-comparison-001/`.
- Raw public-state case trajectories: the comparison's `cases/` directory.
- Controlled replays and commands: `rl/experiments/steady-stochastic-replays-001/`.
- Tools: `rl/compare_steady_checkpoints.py`, `rl/audit_stochastic_cases.py`.

Existing simulator approximations, live tracking differences and independent
live-game validation remain outside this experiment. No stronger app model is
claimed by these results.
