# Selective corrections to the coach

This run completed all three rounds, collecting 143,957 labels from 12,000 games.
It retained the coach. At the user's request it is marked with `STOP` and will
not be continued. The revised [persistent strategy experiment](PERSISTENT_BATTLE_TRAINING.md)
was prepared separately and has now started.

Started November 30, 2026 in `rl/experiments/selective-coach-001` under
`gbl-2026-turns-v2`. The purpose is to find a candidate that improves on the
actual public coach in complete battles, after the earlier three distilled
candidates were rejected. This is a bounded background research job, with no
automatic app deployment.

The baseline calls the public coach for every choice. It does not rely on the
clone's approximation: a zero-override value-policy wrapper supplies the native
coach fallback. Collection asserts that every sampled baseline action equals
the public coach hint. No old replay labels or candidate checkpoints are reused.
The existing corrected-rule executable, inputs and roster banks are copied into
the new run; sources, hashes and settings are recorded in `training.json`.

## Changes to the experiment

- Collect 4,000 fresh games in each of three rounds, sampling up to 12 decisions
  per game. Replay every legal alternative with the coach continuing thereafter.
  Pool these labels because all rounds use the same coach continuation.
- Fit throw, shield and switch value models separately. Each uses three 64-unit
  MLPs trained on whole-game bootstrap samples for 30 epochs at learning rate
  0.0005. Export their exact mean as one native 192-unit MLP. There is no policy
  distillation step.
- Partition complete games approximately 80% for fitting, 10% for margin
  calibration and 10% for diagnostics. Membership is stable across appended
  rounds. Diagnostic outcomes do not select the margin.
- Test margins 0.04, 0.08, 0.12 and 0.20 on calibration labels. A margin needs at
  least 30 overrides from 15 games and positive realized gain to nominate a
  candidate. This is an exploratory filter, not evidence of full-game superiority.
- Each nominated candidate changes only one decision type, with a maximum of
  either one or three overrides per battle. Other choices remain with the coach.

There are at most six candidates per round, rather than a broad unrestricted
policy replacement. Seeds, candidate settings and calibration reports are saved.
The ensemble may reduce variance; whether it improves play is an experiment.

## Acceptance

Each round screens nominated candidates on identical 800-game paired fields
against the coach, spanning both seats and four opponent styles. A candidate
needs at least 0.5 percentage points overall improvement and no style regression
larger than one point. Only the strongest passing candidate is nominated before
confirmation results are inspected.

Confirmation uses 1,600 paired games on a disjoint roster bank and fresh seeds.
It applies the same limits and additionally requires the lower endpoint of a
95% paired matchup bootstrap interval to exceed zero. Bootstrap clusters retain
both seats and all opponent styles for each matchup. A later winner must also
beat the retained incumbent on that confirmation field.

These roster banks are historical research banks; repeated screening and
confirmation are selection, not an untouched final test. The bootstrap is
descriptive and does not correct for repeated adaptive selection. A passing
candidate remains a research result pending an external test and live-game
validation. Remaining deterministic chance-buff/CMP and clock approximations
are unchanged.

## Validation and controls

Before launch, 45 Python checks passed, including exact ensemble export,
whole-game partitions, game-level bootstrapping and paired evaluation integrity.
A 100-game smoke run produced 1,199 labels with zero replay-prefix mismatches.
A separate 16-game native integration fixture loaded the 192-unit ensemble and
made exactly one throw-only override per game, respecting the cap throughout.
These are implementation checks, not measured improvement.

Check progress:

```sh
rl/venv/bin/python rl/start_verified_training.py status rl/experiments/selective-coach-001
tail -30 rl/experiments/selective-coach-001/training.log
```

The IDE sandbox may deny process inspection. In that case, use the manifest
phase and advancing `progress.json` counts to check activity. A finished worker
records `complete` or `failed` with the error. `state.json` records completed
rounds and the retained research policy; `coach.json` remains the baseline.

To request a stop after the current round:

```sh
touch rl/experiments/selective-coach-001/STOP
```

This launcher starts new runs; it does not resume an interrupted worker. Existing
artifacts remain available for diagnosis. Code: `rl/selective_coach_training.py`;
frozen executable code: `rl/experiments/selective-coach-001/source/`.
