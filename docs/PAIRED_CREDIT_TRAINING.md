# Paired action credit and state-only learning

The experiment started November 30, 2026 in `rl/experiments/paired-credit-001`, using the
completed generation-40 Steady checkpoint as its source. This follows the
[checkpoint diagnosis](STEADY_CHECKPOINT_COMPARISON.md), which found that sampled
alternatives sometimes improved individual games, while the network's preferred
choices still followed the coach on all reviewed states.

The aim is to learn to prefer beneficial alternatives, while testing whether
removing the direct coach recommendation helps. There is no automatic app
deployment or claim of improvement before complete-game evaluation.

## Four persistent learners

| Learner | Decision features | Update |
| --- | --- | --- |
| hint-ppo | Public state plus coach recommendation | Ordinary terminal-reward PPO control |
| hint-paired | Same features and initial weights/optimizer as hint-ppo | Paired-action corrective credit |
| state-ppo | Public state, no coach recommendation or base-action hints | Ordinary terminal-reward PPO control |
| state-paired | Same features and initialization as state-ppo | Paired-action corrective credit |

The hint learners preserve generation 40's weights and optimizer. The state-only
learners retain compatible weights but remove the three recommendation inputs;
their input shape requires fresh optimizers. They receive a 40-epoch supervised
warm start on the original corrected-rule coach trajectories, with whole games
held out. Their held-out agreement is about 75.3% overall, so this is a materially
weaker starting policy, not an exact continuation of generation 40. Teacher
actions are warm-start targets only; they are not features or update targets for
the state-only learners during the experiment.

All four lineages persist for 40 generations. Failed evaluations neither reset
nor eliminate a learner. Every generation saves weights and optimizer state.
The controls within each feature family share initial parameters and optimizer
state; the two feature families do not have equal initial playing strength.

## Credit and continuation checks

Each paired base game samples the current policy for the entire battle. Up to
six multi-choice decisions are selected. For each decision, every legal action
is forced in a replay with the original state/action prefix. The learner then
continues under its own policy, never the coach's policy.

Each legal action is evaluated under three matched continuation seeds. The first
uses the original random stream; the other two resample the learner's future
action stream after the fork. The hidden simulator state and opponent style stay
fixed within a root. Thus these are a small conditional Monte Carlo sample,
not independent samples of every possible opponent or hidden state.

An unchanged-action replay must reproduce the full original recorded trajectory
and score. Every alternative must reproduce the pre-choice prefix and targeted
public input. Native packets include raw continuation outcomes and their means;
Python verifies legal masks, finite scores, rollout counts and means. Any replay
mismatch aborts the stage instead of training on inconsistent labels.

The update uses the best measured action, with strength proportional to its
advantage over the collecting policy's expected score. Advantages must exceed
0.05. Tied best actions share target mass. This corrective cross-entropy avoids
giving a nearly impossible alternative an almost-zero gradient solely because
its prior probability was tiny. Targets come from replay outcomes, not coach
recommendations. Equal action values produce no corrective preference.

Updates include a KL anchor (coefficient 0.5), entropy coefficient 0.01 and a
terminal-value target. They use three epochs, learning rate 0.0001, gradient
clipping and a minibatch KL early-stop check at 0.02. PPO controls use three
epochs, the same learning rate/entropy coefficient and their existing safeguard.
Paired labels are generated anew for each collecting policy; stale labels are
not pooled across changing continuations. Reported label-score gains are not
full-battle improvement claims.

## Budget and promotion

Per generation, each PPO learner collects 1,024 games and each paired learner
collects 256 base games. Training uses mirrored seats against all four fixed
opponent styles, with the same initial matchup blocks across methods. Across
40 generations that is 102,400 base games, plus the paired continuations. The
paired method spends more simulated battles per base game; these are not equal
compute-budget controls. Four native workers and one BLAS thread are used.

Every five generations, all four candidates face the same 800-game paired
screening field. Passing requires at least 0.5 percentage points overall gain
and no style regression larger than one point. At most one nominee is selected
before opening a disjoint 1,600-game confirmation field. Confirmation requires
the same checks, a positive lower endpoint of the descriptive paired matchup
bootstrap interval, and at least a 51% score directly against the coach. A later
winner must also beat the retained research incumbent.

The coach benchmark calls the actual public coach rather than relying on a clone
or recommendation-following approximation. Native checks verified that coach
actions and scores agree across both feature schemas. These are repeated research
selection banks; a future winner still needs a new reserved-roster test and
live-game validation. The previous comparison's external rosters must not be
presented as an untouched final test after further tuning.

## Validation and controls

Sixty-one Python checks passed, including finite-difference validation of the new
loss gradient, legal masking, equal-value behavior, corrective credit for rare
better actions and rejection of malformed replay evidence. A short native run
completed two generations for all four learners. Native tests compared sixteen
sampled trajectories with the prior frozen executable, verified coach-action
parity across feature schemas, and checked root indices, states and raw rollout
means under the new collector. Tiny smoke scores are implementation checks only.

The manifest, executable, inputs, relevant source and initialization artifacts
are frozen and hashed. The source generation-40 run is preserved. State commits
after a full generation; completed stage artifacts remain available for review.
No policy is discarded merely for losing an evaluation.

## Gate boundary correction and continuation

The original run stopped after generation 9. Training continues in
`rl/experiments/paired-credit-002` from those exact learner weights and optimizer
states, with the same seeds, configuration and total 40-generation budget.
Generation 10 is the next evaluation checkpoint. The original run remains
preserved in `paired-credit-001`.

The generation-5 PPO control had been denied confirmation because an exactly
permitted one-point style regression was represented as
`-0.010000000000000009`. Gate comparisons now allow an absolute floating-point
tolerance of `1e-12`; promotion thresholds are unchanged. A regression test
covers both the exact boundary and a real excess regression.

The corrected screen nominated that same frozen generation-5 policy before
opening its prescribed disjoint confirmation field. In 1,600 games it scored
69.03125% versus the coach's 68.9375%, a gain of 0.09375 percentage points.
The descriptive paired bootstrap interval was [-1.5, +1.65625] percentage points.
It scored 51.625% directly against the coach, but failed the required overall
gain and positive lower confidence endpoint. The retained champion is therefore
still the coach. See the [amendment evidence](paired-credit-gate-amendment-001.json).

The new run records parent manifest/state hashes, the before/after validation
hashes and the complete reassessment under `validation-amendment/`. Only the
frozen validation comparison was amended; all learner checkpoints, optimizer
states, executable and training inputs were preserved.

The corrected run completed (see below). For a future intentionally resumed stopped/failed worker:

```sh
rl/venv/bin/python rl/credit_assignment_training.py start rl/experiments/paired-credit-002
```

Check status or request a stop after the current generation:

```sh
rl/venv/bin/python rl/start_verified_training.py status rl/experiments/paired-credit-002
tail -30 rl/experiments/paired-credit-002/training.log
touch rl/experiments/paired-credit-002/STOP
```

Normal completion and caught failures release the worker lock. Resume a stopped
or failed worker from its committed generation with the same start command after
intentionally removing `STOP` if present. An abrupt kill can leave a stale lock;
check that the worker has ended before removing it. Completed budgets cannot be
restarted. App deployment and existing simulator approximations are unchanged.

Implementation: `rl/credit_assignment_training.py`, `rl/paired_action_credit.py`,
and the isolated research CLI's stochastic branch collector. Rules version:
`gbl-2026-turns-v2`.


## Search teacher exploration

A bounded search challenger was tested separately from this running experiment.
It compares the frozen coach, the unchanged public coach adapter, single-root
switch search, and root search with one follow-up switch search. Throws and
shields continue under the coach. Child searches use new public observations
and resample their own hidden-state worlds. This is a limited rollout planner,
not full MCTS or POMCP. The pilot permits two early eligible root queries and at
most one executed override per battle; it does not cover all battle phases.

The 64-game pilot (eight roster pairings, both seats, four styles) scored 71.875%
for both search variants versus 67.1875% for the coach. Both search variants
scored only 37.5% directly against the coach. Clustered descriptive intervals
for the overall gain include zero. Nested search added substantial latency
(about 1.14 seconds at p95, versus 119 ms for root-only search) without an overall
score advantage. These results do not establish a stronger training teacher.

All 64 no-search adapter outcomes matched the frozen actual-coach benchmark.
The depth-zero planner also reproduced a frozen planner query on identical
public input. Native compilation succeeded and 81 Python tests passed.
See [pilot evidence and next steps](search-teacher-pilot-001.json).

Research back-line sampling currently draws uniformly from the ranked catalog.
The app's `BackLineGuess` separately uses rank and type-coverage heuristics;
neither is a learned distribution of observed teammate combinations. The next
controlled comparison should separate these priors before training from search.
Observed team frequencies need their own calibration and time/roster holdouts;
rank strength and user check counts must not be labeled actual meta usage.

The isolated pilot command is:

```sh
rl/venv/bin/python rl/evaluate_search_teacher.py rl/experiments/paired-credit-002 \
  --generator /path/to/isolated/generate --output /path/to/new/pilot \
  --pairings 8 --worlds 8 --followup-worlds 4 --queries 2 --workers 2
```

The generator's directory must contain its `PokePartyCore_BattleCore.bundle`.
The pilot captures executable, inputs, sources, commands and per-game outputs;
it does not update this training run or deploy a policy.


## Back-line prior comparison

Three switch-search priors were compared with search depth zero, eight worlds,
two eligible root queries and at most one executed override. The modes are
`--belief-backline-prior uniform`, `rank`, and `rank-coverage`. Rank uses
`1/(catalogIndex + 5)`; coverage multiplies it by the app-style type-synergy
heuristic with strength 0.35 and bounds 0.4 through 3.0. These are heuristic
probabilities, not observed team usage. Each candidate sees only public species
and its own sampled hypothetical partners. All root actions share sampled worlds.

The ablation uses `--belief-independent-prior-streams` to keep active-opponent
energy samples identical across priors. Existing default sampling is unchanged;
a public query reproduced the frozen original planner. Native checks verified
legal sampled rosters and that rank weighting changes the frequency of top-ten
draws. A query with added private-roster/style canaries produced identical output.
This last check covers the serialized query boundary, not all live information flow.

After a 64-game comparison on the previous pilot's pairings, a locked 512-game
new-seed replication compared all three priors without further tuning:

| Policy | Overall score | Direct coach score |
| --- | ---: | ---: |
| Coach | 68.36% | 50.00% |
| Uniform switch search | 69.63% | 51.56% |
| Rank-weighted search | 66.70% | 51.17% |
| Rank and coverage search | 69.82% | 44.14% |

All overall gain intervals include zero. Rank/coverage gained only 0.20 percentage
points over uniform overall and regressed directly against the coach. Uniform
also regressed against the patient style, so it has not qualified as a stronger
teacher either. No variant was promoted or used to start new network training.
The 512-game no-search adapter matched every frozen coach outcome. The native
build and 84 Python tests passed. See [comparison evidence](backline-prior-comparison-001.json).

A local data audit found 143 sessions with opponent files, including 97 with
three distinct listed species, but no explicit format labels in their session
metadata. Species/forms, complete-team status, reveal order and duplicate captures
also need verification. These files were not used to fit usage frequencies.
Top-ten species make up 6.54% of the held-out simulated roster bank; this flat
bank is not a measured real-player meta. A future empirical prior needs its own
prediction calibration and time/roster holdouts.

Run a new controlled comparison with:

```sh
rl/venv/bin/python rl/evaluate_search_teacher.py rl/experiments/paired-credit-002 \
  --generator /path/to/isolated/generate --output /path/to/new/comparison \
  --backline-ablation --pairings 64 --seed 12000201 --worlds 8 --queries 2 --workers 2
```

Use `--games /path/to/captured/games.json` to reproduce a complete paired field.
The native implementation is confined to the research lab; simulator physics,
app behavior and the frozen running experiment are unchanged.


## Phase-aware switch search

The research lab now supports `--belief-query-schedule spaced`. It searches at
the first eligible root, then reserves another query until a publicly observed
team loss or `clock >= max(60 seconds, previous query + 30 seconds)`. A delayed
first query therefore cannot spend the second on the next tick. The default
`early` schedule preserves previous behavior. Episode output records public query
times, remaining living counts, phase labels and mandatory replacements.

The old one-override limit could suppress a later query after an opening override.
The experiment therefore retains that old control and compares early versus spaced
schedules with the same two-query, two-override limits. All use depth zero, eight
worlds, uniform back-line sampling and independent opponent-energy draws. Throws
and shields remain unchanged. This separates scheduling from override-budget changes.

In a new-seed 512-game field (64 roster pairings, both seats, four styles):

| Policy | Overall score | Direct coach score |
| --- | ---: | ---: |
| Coach | 70.70% | 50.00% |
| Old early search, one override | 71.09% | 51.56% |
| Early search, two overrides | 70.31% | 53.13% |
| Spaced search, two overrides | 72.56% | 52.73% |

The spaced schedule gained 2.25 percentage points versus its matched early
control, with a descriptive paired interval of [-1.56, +6.05] points. Its gain
versus the coach was 1.86 points, with the original screen interval
[-1.66, +5.18]. It regressed 1.17 points against the balanced style, beyond the
one-point limit. No candidate passed the prespecified screen; no fresh-roster
confirmation, new network training or policy promotion was started.

The matched early schedule spent its second query at a median 2.5 seconds;
the spaced schedule spent it at 79.75 seconds. All 512 spaced games exercised
a second query: 511 were classified midgame and only one endgame. This experiment
therefore provides little endgame evidence. Seven native schedule boundary checks
passed, eight old coach/control outcomes reproduced, all 512 no-search outcomes
matched the frozen coach, and 85 Python tests passed. Frozen artifacts were
verified. See [phase comparison evidence](phase-search-comparison-001.json).

Reproduce the experiment in a new directory with:

```sh
rl/venv/bin/python rl/evaluate_search_teacher.py rl/experiments/paired-credit-002 \
  --generator /path/to/isolated/generate --output /path/to/new/comparison \
  --phase-ablation --pairings 64 --seed 12000401 --worlds 8 --queries 2 --workers 2
```

The next diagnostic is to audit helpful and harmful later switch decisions before
expanding the search. Endgame targeting and throw/shield search remain separate
experiments. Simulator and app behavior are unchanged.


## Later-switch causal audit

All 512 phase-search games reproduced with the frozen engine and passive public
event logs. Of their second scheduled choices, 184 differed from the coach.
For every changed choice the audit fixed the same opening action, disabled search,
and compared the coach's later action with the planner's action followed by coach
continuation. A coach-action no-op preserved the queried states, public event log
and score; inserting the planner's action reconstructed its recorded behavior and
score. Public decision states, action legality and the pre-decision event prefix
were checked. This does not serialize or prove equality of all private simulator
state.

Among the 184 later substitutions, 22 helped, 20 hurt and 142 left the terminal
score unchanged. They contributed a net two score units across 512 games, or
+0.39 percentage points. A separate replay of all 512 early-two controls verified
identical opening decisions and reproduced every control outcome. The ordered
attribution, relative to an unchanged coach continuation, was:

| Component | Helped | Hurt | Contribution across 512 games |
| --- | ---: | ---: | ---: |
| Common opening action | 33 | 25 | +1.46 points |
| Early second action, opening fixed | 27 | 36 | -1.86 points |
| Spaced later action, opening fixed | 22 | 20 | +0.39 points |

Thus much of the spaced schedule's advantage over early-two came from avoiding
harmful early overrides. These are conditional, ordered effects on consumed games,
not independent training credits or new confirmation results. Mandatory replacement
alternatives had nine helpful and nine harmful outcomes with zero net score gain;
voluntary alternatives had 13 helpful and 11 harmful outcomes with net gain two.

Retrospective estimated-margin bins suggest a confidence check worth testing:
choices above a 0.25 estimated score margin had nine helpful and three harmful
outcomes, while smaller margins had 13 helpful and 17 harmful outcomes. The bins
were examined after outcomes were known and do not validate that threshold.
Even one choice with estimated margin 0.75 turned a win into a loss, so a larger
point estimate alone does not guarantee reliable planning.

The reusable audit is `rl/audit_phase_switches.py`; its verification gates have
unit coverage. All 89 Python tests passed. See [audit evidence and selected cases](phase-switch-audit-001.json).
No policy or teacher training was started. The next experiment should freeze a
confidence-checking rule and evaluate it on new paired games.


## Independent confirmation of later proposals

The research-only flag `--belief-confirm-later` preserves the opening and the
original eight-world later proposal. A proposed later override is frozen before
two new 32-world samples compare only that action with the coach action. Each
batch must have positive average paired advantage; pooled advantage must be at
least 0.05 and `mean - 1.96 * pairedSampleSD / sqrt(64)` must exceed zero. The
new samples may veto the proposal but may not select a different alternative.
Raw paired outcomes and seeds are recorded and independently checked in Python.
The approximate bound measures stability under the sampled belief model; it does
not establish that the model matches the actual opponent.

The fixed rule was tested on 512 new-seed games with identical opening decisions,
proposal inputs and eight-world values across filtered and unfiltered planners:

| Policy | Overall score | Direct coach score |
| --- | ---: | ---: |
| Coach | 71.00% | 50.00% |
| Ungated spaced search | 69.14% | 46.88% |
| Later-confirmed spaced search | 69.73% | 47.66% |

Of 141 proposed later overrides, 63 were accepted and 78 vetoed. Vetoes helped
12 games, hurt nine and left 57 unchanged. Accepted proposals, compared with a
coach continuation under the same opening, helped nine games, hurt six and left
48 unchanged. The gate added 0.59 percentage points versus its control on this
field, but did not qualify against the coach. No fresh-roster confirmation or new
network training was started. See [confidence comparison evidence](confidence-search-comparison-001.json).

The gate added 18,048 paired battle simulations. Its full decision p95 was about
147 ms versus 48 ms for the unfiltered control; these are CLI timings, not device
latency. The native build, four statistics controls, seven schedule controls and
91 Python tests passed. Eight archived outcomes reproduced. Every game's opening,
proposal state, raw confidence arithmetic and accept/veto action were checked.

A final opening-only replay fixed the same opening action and then followed the
coach. It scored 69.04%; 248 changed openings were replayed natively and unchanged
openings reused the frozen coach outcome. Those opening decisions contributed
-1.95 percentage points, while the filtered later choices contributed +0.68.
This attribution suggests testing the same gate on opening overrides next; it
does not establish future performance or justify retuning on these outcomes.

Reproduce this comparison in a new directory with:

```sh
rl/venv/bin/python rl/evaluate_search_teacher.py rl/experiments/paired-credit-002 \
  --generator /path/to/isolated/generate --output /path/to/new/comparison \
  --confidence-ablation --pairings 64 --seed 12000701 --worlds 8 --queries 2 --workers 2
```

Default behavior, frozen training runs and app policy deployment are unchanged.

## Opening and both-stage confidence comparison

The research flag `--belief-confirm-opening` applies the existing confirmation
rule to the first scheduled switch query. It can be combined with
`--belief-confirm-later`. The original eight-world proposal is recorded before
validation and can only be accepted or vetoed. The two independent 32-world
batches, 0.05 minimum pooled advantage, positive batch means and positive
approximate lower bound are unchanged.

An opening veto can change later observations and query timing. Validation
therefore checks every action against its own frozen proposal, matches the first
public input across all variants, and requires later input parity when the
opening action is unchanged. Opening-only and both-stage planners must also
produce identical opening decisions. Both raw batches and their arithmetic are
retained for every confirmation.

The screen was fixed before new-field execution: 64 roster pairs, mirrored
seats, four opponent styles, seed 12000901, eight proposal worlds, two spaced
queries and at most two overrides. Opening-only and both-stage confirmation are
the new candidates; ungated and later-only search are controls. A candidate needs
at least 0.5 percentage points overall gain over the coach, no style regression
greater than one point, a positive clustered descriptive interval lower bound,
and at least 51% directly against the coach. The highest-scoring passing new
candidate must be locked before any fresh-roster confirmation. These development
rosters have been used before; a new seed does not make them an independent final
test.

Reproduce the comparison in a new directory with:

```sh
rl/venv/bin/python rl/evaluate_search_teacher.py rl/experiments/paired-credit-002 \
  --generator /path/to/isolated/generate --output /path/to/new/comparison \
  --opening-confidence-ablation --pairings 64 --seed 12000901 \
  --worlds 8 --queries 2 --workers 2
```

The first execution stopped after 122 recorded cases because the comparison
checker assumed every game reached two queries. Case 122 reached only one. The
checker now accepts matched one-query games only when no later confirmation was
performed and terminal scores agree. A regression test covers this case; all
125 complete archived cases pass the corrected checks. The unchanged field and
native executable were rerun under `opening-confidence-pilot-002`, preserving
the original fixed protocol. This correction changes validation, not decisions.

The completed 512-game field produced:

| Policy | Overall score | Direct coach score |
| --- | ---: | ---: |
| Coach | 68.65% | 50.00% |
| Ungated spaced search | 68.95% | 51.56% |
| Later-only confirmation | 69.43% | 54.30% |
| Opening-only confirmation | 69.92% | 51.95% |
| Both-stage confirmation | 69.43% | 53.12% |

Opening-only confirmation passed the overall-gain, style-regression and direct
coach checks. Its +1.27-point gain had a clustered descriptive 95% interval of
[-1.86, +4.49] points, so it failed the uncertainty check. Both-stage confirmation
also failed that check and regressed 2.34 points against the balanced opponent.
Neither new candidate qualified. No nominee was selected, no fresh-roster
confirmation was run, and no student training or app policy change was made.

The opening gate accepted 28 of 224 proposed overrides and vetoed 196. Compared
with ungated spaced search, opening-only confirmation helped 33 games, hurt 28,
and left 451 unchanged, for +0.98 points; that contrast also had an interval
spanning zero. Both-stage confirmation tied later-only confirmation overall and
lost 0.49 points to opening-only confirmation. These comparisons measure complete
policies; an opening veto can also change subsequent proposals.

The full decision p95 was about 279 ms for opening-only confirmation and 281 ms
for both-stage confirmation, versus 52 ms for ungated spaced search. These CLI
measurements are not device latency. All 95 Python tests passed, the native
build passed, 16 archived games reproduced across five existing policies, and
all raw confidence calculations and accept/veto actions were checked. Frozen
inputs and executable hashes matched at completion. See the
[complete evidence and fixed protocol](opening-confidence-comparison-001.json).

The next diagnostic should audit accepted opening overrides against exact
coach continuations under the same initial game, before generating student
labels. The current evidence suggests a possible gain but does not establish a
teacher that reliably outclasses the coach.


## Completion of the 40-generation run

`paired-credit-002` completed all 40 generations on December 1, 2026. No learner
passed a screen after generation 5, so no further confirmation field was opened.
The retained policy is still the coach. Overall screen scores (800 paired games
each; the coach scored 68.8–72.3% on the same fields):

| Generation | hint-ppo | hint-paired | state-ppo | state-paired |
| ---: | ---: | ---: | ---: | ---: |
| 5 | 73.3% | 53.6% | 44.2% | 42.8% |
| 10 | 68.8% | 47.2% | 43.8% | 38.4% |
| 20 | 69.7% | 39.1% | 45.1% | 38.9% |
| 30 | 68.6% | 38.6% | 47.1% | 37.9% |
| 40 | 68.4% | 33.6% | 44.8% | 33.2% |

The hint PPO control stayed within noise of the coach (generation 40: −0.44
points, descriptive interval [−2.4, +1.4]). Its greedy choice matched the coach
on every sampled generation-1 state throughout, so it remained a coach copy. The state-only PPO learner
never recovered from its weaker warm start. Both paired learners declined steadily: by
generation 40 they trailed the coach by 35 points, with intervals far below zero. The paired
collectors' own sampled scores fell from 65.0% to 38.7% (hint) over the run.

## Why paired credit drifted

`rl/audit_paired_labels.py drift` evaluates every checkpoint on the generation-1
label states. The hint-paired median gap between its top two action probabilities fell
from 0.975 to 0.065. Its greedy agreement with the coach fell to 71% for throws,
64% for shields and 36% for switches. The policy flattened rather than
learning a consistent alternative strategy.

Two properties of the label rule explain this:

1. **One-sided targets.** The advantage is measured against the collecting
   policy's expected score. A near-deterministic policy's baseline is
   essentially its greedy action's value, so only alternatives can clear the
   0.05 threshold. In generation 1, 221 of 224 active labels targeted a
   non-greedy action. Rows where the current action was best produced no
   reinforcing gradient. The KL anchor follows the latest collector, not the
   initial policy, so the push away from greedy compounds across generations.
2. **Per-world labels.** Continuations reseed only the learner's own actions
   after the fork. Teams, hidden simulator state and the scripted opponent stay
   fixed. `rl/audit_paired_labels.py holdout` recollected 512 generation-1 games
   from the initial policy with six continuations per action. It selected labels on three and
   scored them on the other three. Labelled alternatives kept +0.51 to +0.54 of their
   +0.66 selected gain. Labels with a full win/loss margin kept +0.85 to +0.87.
   Outcomes are therefore close to deterministic once the world and action are
   fixed. The extra continuations add little information, and the labels
   describe the best action *in that hidden world*. Publicly identical states
   from other worlds receive different targets. A public-information policy
   fitted to these conflicting targets moves toward indifference.

Across all multi-choice rows, the best alternative's six-rollout mean exceeded the
greedy action's by only 0.022. That figure also uses the fixed worlds and selects the best
alternative, so it is an upper-biased estimate.

## Next step

Do not start another persistent paired run with this label rule. A usable target
needs both of the following:

- outcomes averaged over resampled hidden worlds at the fork, consistent with
  the public observation (as `BeliefSwitchLab.rootValues` does for search), and
- a two-sided target that can confirm the current action, anchored to a fixed
  reference policy.

Before any training, rerun the holdout audit with world resampling. Labels whose
held-out gain survives *across* worlds are the only candidates worth distilling.
Prior multi-world evidence (switch-only gains that did not confirm on fresh fields)
suggests this signal will be small. See the [completion evidence](paired-credit-completion-001.json).
