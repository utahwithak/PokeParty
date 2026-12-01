# Coach training validation

The subsequent [battle-rules audit](BATTLE_RULES_AUDIT.md) found mechanics
discrepancies and limited action opportunities. These are now corrected under
`gbl-2026-turns-v2`; [fresh training](RULES_V2_TRAINING.md) uses new labels and
version checks. Historical results below measure the earlier simulator, not
verified live-game performance. The earlier replay-label experiment was stopped
before fitting a candidate and has not been resumed.

The coach-initialized trainer in `rl/coach_iteration.py` now separates validation
by complete game, with stable assignments across appended rounds. Its team banks
are snapshotted in `team_banks.json` and verified by SHA-256 when resuming, so an
ongoing source league cannot silently change the run's training/evaluation split.

Evaluation excludes training rosters even when lead order, moves or shadow status
changes. Candidates must pass screening and confirmation on disjoint roster banks,
meet the configured overall gain, and respect regression limits against every
opponent style. The default overall gain is 0.5 percentage points; style and coach
regression limits are each 1 point. Paired game inputs, outcomes and policy hashes
are retained beside each round's gate report.

Both banks are used for selection. Repeated rounds and roster sharing within a
bank mean these results are descriptive, not statistical proof. An external test
on previously unused rosters and real tracking conditions is still required before
deployment. Resuming an older run records that its roster banks may already have
been used by earlier gates.

## Existing runs

Multi-world labels already have game IDs and can use the stable split. Older
`labels.npz` files from exact replay iteration do not contain game IDs. The trainer
refuses to reuse those labels with a decision-level split; preserve that run and
start a new one. Existing clone artifacts also retain their historical validation
limitations. New clones store game IDs and validate on complete games.

World-value diagnostics report throw, shield and switch decisions separately.
`labelGain` measures alternatives in generated belief worlds; it does not measure
improvement in complete evaluation battles. Shield roots sample an incoming move
rather than replaying the actual shield prompt. Sampled energy, moves, back lines,
timing reconstruction and coach continuations remain assumptions in those labels.

## Isolated audit

Use the existing Python environment and a new output directory:

```sh
VECLIB_MAXIMUM_THREADS=1 OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 \
rl/venv/bin/python rl/coach_iteration.py audit rl/runs/coach-iteration-001 \
  --output /private/tmp/pokeparty-coach-validation-new \
  --evaluate --field 60 --workers 4
```

This refits the saved world labels with stable game groups and compares all
decision types, no shield changes, and switches only. It writes models, diagnostics
and paired game results into the audit directory, including its scratch files.
It does not update the source run or app policies. Existing output directories
are rejected to preserve earlier evidence. Omit `--evaluate` for label diagnostics
only. New audits also record source, generator, policy and input hashes.

## November 30, 2026 experiment

The [saved report](coach-validation-001.json) used 191,991 existing labels from
24,000 games: 21,632 training games and 2,368 validation games. The refit used 128
hidden units, 30 epochs and a 0.04 override margin. Each policy then played the
same 480 battles (60 sampled pairings, both sides, four opponent styles), for
1,920 battles in total. The evaluation seed was 4,000,037. Full game files and
models were written to `/private/tmp/pokeparty-coach-validation-001`.

| Policy | Overall score | Difference from baseline |
| --- | --- | --- |
| Retained baseline | 72.81% | — |
| All decision types | 69.79% | −3.02 points |
| No shield changes | 69.79% | −3.02 points |
| Switch changes only | 72.60% | −0.21 points |

On held-out label games, the chosen overrides averaged +0.0668 against the
baseline choices in generated worlds. Yet the full policy lost 3.02 points in
complete battles. Disabling throw and shield changes removed most of this loss;
disabling shield changes alone did not affect these outcomes. This implicates
throw changes or their interactions with later decisions in this field. It does
not establish that switch changes improve play, or isolate a single simulator bug.

## Exact throw replay audit

The follow-up [replay report](throw-replay-audit-001.json) compares the same throw
decisions in generated worlds and exact full-game replays. It used 60 pairings,
both seats and four styles (480 evaluation games), up to 16 sampled throw decisions
per game, and 16 worlds per decision. The evaluation seed was 4,000,061. These are
exploratory results on historical selection rosters.

Of 6,519 sampled decisions, the model would override the coach on 125. On those
125 decisions, its average predicted gain was +0.0688, the generated-world gain
was +0.0420, and the exact replay gain was −0.0600. Six exact changes helped,
fourteen hurt, and 105 did not change the terminal score. These are conditional
decision-level differences, not changes in the overall win rate.

| Throw policy | Overall score | Difference from coach |
| --- | --- | --- |
| Coach | 70.73% | — |
| Zero overrides | 70.73% | 0.00 points |
| At most one override per battle | 69.79% | −0.94 points |
| Repeated overrides | 69.38% | −1.35 points |

The zero-override control reproduced the coach in every game. Every capped
policy made at most one change. A single change was already harmful on average
in this field, so compounding changes cannot fully explain the loss. The audit
supports changing the throw training targets; it does not identify a unique
cause among sampled resources, root reconstruction and model generalization.

Throw observations currently zero their switch timers and pending fast moves.
`rootValues` samples opponent energy, unrevealed moves and back lines rather than
replaying the source decision. Its root setup also omits the pending-fast and
charged-end restoration used by the separate switch rollout implementation.
These assumptions explain why generated worlds and exact replays need separate
measurement. The audit leaves these observation and simulator contracts intact.

`rl/audit_throw_replay.py` freezes its executable, resource bundle, inputs and
relevant source files in a new directory. It saves paired raw outcomes, exact
commands, hashes and a resumable progress report. Exact outcomes remain labels;
they are never added to the policy's public feature vector. Full artifacts for
this audit are in `/private/tmp/pokeparty-throw-replay-001`.

```sh
rl/venv/bin/python rl/audit_throw_replay.py rl/runs/coach-iteration-001 \
  --policy /private/tmp/pokeparty-coach-validation-001/values.json \
  --generator /private/tmp/pokeparty-throw-engine/generate \
  --output /private/tmp/pokeparty-throw-replay-new \
  --field 60 --branches 16 --worlds 16 --workers 4
```

The diagnostic executable must be built from the updated native source. It adds
`--agent-branch-kind throw` and a research-only `maximumOverrides` model field.
The field limits changes made by q-margin policies; omitting it preserves the
existing behavior. No shipped app policy uses this field.

## Training with replay throw targets

For a prepared research run, enable the alternative targets explicitly:

```sh
rl/venv/bin/python rl/coach_iteration.py worlds /path/to/research-run \
  --throw-labels replay --rounds 1 --games 4000 --branches 8 --worlds 16
```

This runs matched exact and generated-world branches, verifies the feature
schema, baseline, sampled public inputs, legal actions and replay consistency,
and replaces only throw outcomes with the exact outcomes. Shield and switch
targets retain generated-world outcomes. The dataset is
`labels_replay_throws.npz`; `source` records each row's target provenance. Default
world-only training continues to use `labels_worlds.npz`. Labels from these two
modes are never pooled into the same file.

Exact replays use the champion's continuation from that round, so older exact
throw labels receive an age weight (default decay 0.7 per round). Generated-world
targets retain their coach continuation and unit weight. All candidates still
require screening and confirmation; changing label sources does not bypass the
gates or establish that the resulting policy improves play.

A two-round integration check generated 640 labels in an isolated temporary run,
verified source-state preservation and separate dataset storage, and retained the
original baseline under a deliberately unreachable promotion threshold. This
was a plumbing check, not performance evidence.

Broader league support and a GPU backend remain separate follow-up work; neither
is enabled here.
