# Corrected-rule training run

Completed all three rounds November 30, 2026. All candidates were rejected;
`round-000.json` remains retained. See [results](RULES_V2_RESULTS.md).

Started November 30, 2026 in `rl/experiments/gbl-rules-v2-001` (workspace-local;
not the external `rl/runs` symlink). Rules version: `gbl-2026-turns-v2`.

The job first generates 1,000 fresh public-coach games and fits a 64-unit clone,
then runs three bounded improvement rounds of 2,000 games each. Each game samples
up to eight decisions for exact counterfactual replay over legal throw, shield,
and switch actions. Four native workers run with one BLAS thread each. Policy
and value fits use 20 epochs; value networks have 128 hidden units.

Every candidate is screened on 480 paired games per policy, then confirmed on a
disjoint roster bank if screening passes. Complete-game validation splits are
stable. Acceptance requires at least 0.5 percentage points overall gain with
style and coach regressions limited to one point. These repeated selection gates
are descriptive; they are not an independent statistical test or live-game proof.

The run has fresh labels and weights, frozen inputs, team banks, executable,
relevant source files, rule metadata and SHA-256 records in `training.json`.
Historical source artifacts supply teams, game data and teacher policies only.
Neither historical labels nor checkpoints are resumed. Replay prefix mismatches
abort training rather than fitting inconsistent targets. App deployment remains
unchanged even if a candidate passes research acceptance.

The small `gbl-rules-v2-smoke` job completed one full round with zero replay-prefix
mismatches. Its 20 coach games contained 321 holds, 129 charged choices, 63 shield
declines, 35 shields, and both stay and replacement choices. Its tiny clone was
weak and its candidate was rejected; this is plumbing validation, not evidence
that the new policy is stronger. The larger run records its own action histogram
and held-out coach agreement in `clone_diagnostics.json`.

Check the durable worker and latest completed-game count:

```sh
rl/venv/bin/python rl/start_verified_training.py status rl/experiments/gbl-rules-v2-001
tail -30 rl/experiments/gbl-rules-v2-001/training.log
```

Request a stop after the current stage/round:

```sh
touch rl/experiments/gbl-rules-v2-001/STOP
```

Progress is saved in `progress.json`; `state.json`, `round-*.json`, gate reports,
paired raw episodes and per-round metrics retain the research results. The
launcher and its frozen copy are `rl/start_verified_training.py` and
`rl/experiments/gbl-rules-v2-001/source/start_verified_training.py`.

Remaining simulator approximations: chance buffs and equal-Attack CMP use
deterministic choices; the 240-second clock convention and correspondence with
live battle recordings require independent calibration. See the
[battle-rules audit](BATTLE_RULES_AUDIT.md) for corrected fixtures and references.
