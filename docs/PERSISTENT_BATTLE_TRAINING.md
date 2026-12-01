# Persistent strategy development

Completed all 40 generations November 30, 2026 in
`rl/experiments/persistent-coach-001`. It retained the coach. The
[fixed-field checkpoint comparison and controlled battle review](STEADY_CHECKPOINT_COMPARISON.md)
are also complete. The previous selective-correction run had completed and
now has a `STOP` marker. Its checkpoints are preserved.

This experiment separates continued development from research promotion.
Every learner keeps training for the configured budget even when a checkpoint
loses to the coach. The research champion changes only after passing evaluation.
No model is automatically deployed to the app.

## Development budget

Three persistent learners each train for 40 generations of 1,024 complete games:
122,880 training games in total, excluding evaluation. Four native workers use
one BLAS thread each. Evaluation runs every five generations. Promotion is first
eligible at generation ten; learners continue through generation forty regardless
of rejection or promotion.

| Learner | Initial mean maximum action probability | Learning rate | Entropy coefficient |
| --- | --- | --- | --- |
| steady | 0.90 | 0.0001 | 0.01 |
| balanced | 0.75 | 0.0002 | 0.03 |
| exploring | 0.60 | 0.0003 | 0.06 |

All start from the corrected-rule coach clone, with softened action logits to
permit exploration. The targets above are measured over a sample of historical
coach states; these are not fixed epsilon-greedy action probabilities. The value
head is preserved. A public coach recommendation remains an input feature, but
it neither forces the action nor supplies training targets.

Learners sample their own decisions for the entire game across throw, shield and
switch actions. There are no per-battle override caps, single-kind restrictions
or returns to coach-controlled continuations. Terminal win/draw/loss rewards
train clipped PPO with the existing KL safeguard and gradient clipping. Each
generation retains its policy and optimizer state. Different exploration
settings are hypotheses, not a guarantee against collapse or weak learning.

Half of training games face the coach or scripted opponents, one quarter face
the preceding committed population, and one quarter face recent archived
checkpoints (falling back to current peers before an archive exists). Both seats
are played for each sampled matchup. Historical checkpoint files remain saved;
the active historical-opponent pool uses the most recent twelve checkpoints.
Only the frozen training roster bank supplies training games.

## Evaluation and persistence

Each checkpoint uses a common 800-game paired screening field against the public
coach. Screening nominates at most one learner, before opening the disjoint
1,600-game confirmation field. Confirmation requires at least 0.5 percentage
points overall gain, no style regression over one point, and a positive lower
endpoint of a descriptive 95% paired matchup bootstrap interval. A later winner
must also beat the retained incumbent. Evaluations sample the learned stochastic
policy on reproducible paired seeds; they do not silently replace it with an
argmax policy.

Research roster banks and repeated gates are selection data. A passing result
still needs an untouched external test and live-game validation. Remaining
chance-buff, equal-Attack CMP and battle-clock approximations are unchanged.
Full-game terminal credit can remain noisy, and the longer budget does not
guarantee a new strategy or a stronger policy.

`state.json` commits after an entire generation, including periodic evaluation.
All generation policies and optimizer states are kept. A failed generation does
not advance committed state. Resuming replays that generation from committed
weights, optimizer state and reproducible matchup seeds. Saved game inputs,
outcomes and action counts support reconstruction and collapse checks.

## Validation and controls

Fifty Python checks passed, including exploration initialization, exact optimizer
continuation, mixed-opponent coverage, and preservation of every learner after a
rejected evaluation. Native smoke runs exercised full-policy trajectories and
peer opponents. A three-generation smoke run evaluated every generation and
advanced all three learners' optimizer steps without resets: steady 9→18→24,
balanced 6→12→18, and exploring 6→12→18. Native probabilities and value predictions
passed the PPO collector's numerical agreement checks. Tiny smoke evaluation
scores are implementation checks, not evidence of improvement.

The prepared manifest and frozen sources are in the run directory. Start the
prepared budget explicitly:

```sh
rl/venv/bin/python rl/persistent_battle_training.py start rl/experiments/persistent-coach-001
```

Check status and request a stop after the current generation:

```sh
rl/venv/bin/python rl/start_verified_training.py status rl/experiments/persistent-coach-001
touch rl/experiments/persistent-coach-001/STOP
```

Resume a worker that recorded `stopped` or `failed` using the same start command,
after intentionally removing its `STOP` marker if present. Completed budgets
cannot be restarted. A lock prevents duplicate workers; an abrupt external kill
can leave a stale lock, which must be checked before removal. Do not remove a
live worker's lock. Normal completion and caught failures release it.

Implementation: `rl/persistent_battle_training.py`. Frozen executing sources:
`rl/experiments/persistent-coach-001/source/`. Rules version:
`gbl-2026-turns-v2`. App deployment remains unchanged.
