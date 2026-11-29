# Battle training loop

The first slice captures live decision states and makes a complete, isolated
throw/hold policy improvement round runnable with one command. It does not
automatically change the live player's weights.

## Run an experiment

From the repository root, build the generator and run the trainer with Python
and NumPy (the existing `rl/venv` already supplies them):

```sh
zsh rl/build.sh
rl/venv/bin/python rl/train_battler.py --run-dir rl/runs/round-001
```

For a small pipeline check:

```sh
rl/venv/bin/python rl/train_battler.py \
    --run-dir rl/runs/smoke-001 \
    --pool-size 40 --train-teams 12 --eval-teams 8 \
    --eval-seeds 9090 --biases 0,10,20
```

Each run directory must be new. The runner snapshots the game data and deployed
shield, switch, and throw weights; generates counterfactual throw labels; trains
an additional conservative throw-policy round; and evaluates baseline and
candidate against rules, engine-blind, nuke and spam opponents. Both seats and
team assignments are played. Wins come from the simulator's winner, with half
credit for ties. HP/battle rating is recorded separately.

Training and evaluation use different seeds, and evaluation excludes every
training roster even if its lead or moves differ. The trainer also uses its
existing game-grouped validation split. Dataset ordering and exported team
identities are stable across worker completion order. Generation rejects labels
that fail its deterministic replay spot checks.

The round runner passes `--selection-margin` to the throw trainer so checkpoint
selection scores the same conservative override decision used by the player.
The trainer's standalone default remains greedy checkpoint selection for older
callers. Weight files record both the selected-policy regret and greedy regret;
full-game evaluation still determines whether the policy improves.

Artifacts:

- `manifest.json`: configuration, input/source/binary hashes, Python/NumPy
  versions and completion/failure status.
- `source/` and `engine/`: captured source files, trainer, executable and its
  resource bundle, so later edits/rebuilds cannot silently alter this experiment.
- `commands.jsonl` and logs: exact arguments and subprocess output.
- `training_teams.json`, `throw_dataset.jsonl`, `throw_meta.json`: the curriculum
  and labels used for this round.
- `throw_candidate.json`: a new network stacked over the snapshotted baseline
  using the configured override margin.
- `eval-*.json`: exact evaluation teams and individual game outcomes.
- `summary.json`: candidate versus baseline, plus their results against each
  common opponent, separately for each seed and energy-error condition.

The summary is descriptive, not a significance test. Seats and repeated team
pairings are correlated. Nothing in this pipeline copies weights into app
resources or automatically promotes a candidate. If any evaluated condition's
mean field delta is nonpositive, it recommends keeping the baseline. Otherwise
it recommends independent tests of the candidate, rather than deployment.

## Supply hill-climber teams

`--teams teams.json` replaces the random training curriculum with an array of
teams. Each team is an array of three `TeamMember` values. At least four diverse
teams are recommended to obtain both training and validation games:

```json
[
  [
    {"speciesId":"azumarill","fastMoveId":"BUBBLE","chargedMoveIds":["ICE_BEAM","PLAY_ROUGH"],"shadow":false},
    {"speciesId":"skarmory","fastMoveId":"STEEL_WING","chargedMoveIds":["SKY_ATTACK","BRAVE_BIRD"],"shadow":false},
    {"speciesId":"swampert","fastMoveId":"MUD_SHOT","chargedMoveIds":["HYDRO_CANNON","EARTHQUAKE"],"shadow":false}
  ]
]
```

The snippet illustrates one team's shape; supply additional teams. Use IDs and
legal moves from the experiment's game master. The loader checks every member
and rejects invalid moves, duplicate species/moves, and unsupported IV, buddy,
or mega overrides. This version uses Great League (1500 CP), PvP-optimal stats,
one or two charged moves, and the supplied lead order. Supplied teams retain
their moves; random training/evaluation can include off-meta charged moves.

Hill-climber results can be adapted with
`results.teams.map { $0.members.map(\.member) }`. An automatic export action and
alternating optimizer/training scheduler are future work. To continue a tested
chain in another experiment, use `--base-chain` followed by the previous run's
`inputs/throw_base_*.json` files in order and its `throw_candidate.json`.

## Bounded improvement loop

Run three progressively larger training rounds, retaining an offline simulator
champion only after screening and separate confirmation:

```sh
rl/venv/bin/python rl/battle_training_loop.py --run-dir rl/runs/loop-001
```

Defaults: 200, 300, then 400 training teams, 25% decision sampling, four workers,
two new screening seeds per round, and energy biases 0/10/20. Screening uses
40 teams per condition; confirmation uses 60. `--team-counts` bounds the loop
and can select different curriculum sizes; `--workers` caps engine and numerical
library threads. It does not run indefinitely or install a background service.

The experiment gate requires at least a 0.5 percentage point mean field gain,
no negative field condition, at least 51% head-to-head score in every condition,
and no opponent-style drop greater than two percentage points. Those are
conservative heuristics, not statistical significance claims. Confirmation must
pass the same gate using fresh seeds and excluding all rosters from previous
training/evaluation and current screening. Later screening excludes earlier
rosters as well, using the round runner's `--exclude-teams` option.

`loop.json` is updated atomically with each round's state, rejection reasons,
screening/confirmation report paths, and the retained champion's weight chain.
Per-round logs and all candidate artifacts remain available. Rejected rounds
continue from the retained champion; accepted rounds append the new network to
it. A changed input/model/generator aborts the loop. Interrupting or failing a
round records its status. Start another loop in a new directory to continue;
automatic resume is not implemented.

Acceptance only updates the loop's local champion list. The app's shipped weights
are never replaced by either script. Hill-climber scheduling, real-position
training, shield/switch learning and live promotion remain separate next steps.

## Review full-game regressions

Compare baseline and candidate on matching teams, opponents and seats, and export
ten diverse losing matchups with exact reproduction commands:

```sh
rl/venv/bin/python rl/review_battler.py rl/runs/loop-001/round-001 \
    --output rl/runs/review-001 --replay
```

Use a new output directory for each review. `review.json` reports paired gains,
regressions and wins converted into losses by opponent style. Each `case-*`
folder contains both teams, the condition and expected results, and the replay
command. `--replay` verifies both policies' scores AND ratings. Missing pairs,
duplicate scenarios, changed model/data files, and mismatched replays fail.

Older captured generators can reject a special charged move which their ranking
data recommends (Return on Noctowl was one such case). The current team loader
accepts a move present in either the species list or its archived ranking, while
still rejecting unknown/unlearnable moves. For an older run, `--generator rl/generate`
uses a rebuilt engine, copies it into the review directory and records both
engine hashes. Outcome/rating verification remains mandatory when `--replay`
is selected; archived models, game data and original generator stay intact.

These cases reproduce complete starting matchups. They do not identify the first
bad decision or prove a particular action caused the loss. They are diagnostic
examples drawn from evaluation; using them as a future training curriculum
requires new held-out evaluation rather than reusing the original benchmark.

## Capture live feedback

With the HUD's existing recording option enabled, a Read Screen session now
saves `decisions.jsonl` alongside its frames, clicks, team and opponents. No
extra UI step is needed. It contains:

- Schema version, battle number and recording-relative time.
- The player's believed `BattleSituation`: HP, energy bounds, shields, roster,
  bench energy/HP, revealed opponents, moves, cooldowns and switch timers.
- The planned action, including hold/fast move, charge, shield, replacement,
  voluntary switch and undercharge choices.
- Separate input attempt, delivery and failure events captured before tracker
  mutation. Delivery means the transport returned successfully; game acceptance
  must be checked against later observations.
- The observed result when available. An absent result stays unknown.

Observations are sampled twice a second and whenever the action/result changes.
Driver inputs and transport completion latency are logged separately. Encoding and writing occur on the recording
writer actor when the session closes. `session.json` records app build and trace
write/failure counts. An interrupted process can lose the buffered trace; frame
and click recordings retain their existing behavior. App build is not a hash of
the complete live policy configuration.

### Export states from older recordings

Existing `readings.jsonl` sessions can also produce structured observations:

```sh
zsh tools/practice-battler/build.sh
mkdir -p rl/runs/replay-export-001
tools/practice-battler/bin/replay --rescore --no-rollouts \
    --decision-trace rl/runs/replay-export-001/decisions.jsonl \
    recordings/2026-11-27T201926-HUD
```

Place all options before the final recording-folder argument. Pass
`--throw-nets a.json,b.json` to recompute advice with a chosen throw chain.
The exporter refuses to overwrite an existing trace and writes a provenance
sidecar ending in `.metadata.json`. It preserves unknown values and observed
results. The exported states cover every processed snapshot, including any
optional reread HP/button snapshots; live recording uses its own sampling rate.

Export mode deliberately skips `opponents.json`, which records knowledge from
the end of the battle and can reveal later opponents/moves. Other replay modes
retain their existing behavior. These are reconstructed observations and
recomputed planned actions, not historical bot actions or teacher labels. Timing,
advice execution and inference can differ from the original live run. Recording
replay infers its league; the first simulator training loop remains Great League.

## Remaining steps

1. Convert well-observed real decisions into resumable scenarios, preserving
   uncertainty about opponent energy, moves and unrevealed slots. Compare
   branches over plausible hidden states; skip positions that cannot be rebuilt.
   These traces currently collect evidence; they are not automatically labels.
2. Fix remaining privileged shield/switch features in simulator training, and
   model observation error, timing and input delay. The current evaluator varies
   throw energy bias but does not reproduce the entire live driver or its
   safeguards. Validate that its branch predictions match recorded transitions.
3. Extend policy improvement to shield/switch decisions with shared team context
   and, if needed, recurrent memory. Include older policy versions as opponents.
4. Freeze the player, hill-climb teams against a fixed opponent population, add
   diverse strong teams/counterteams to training, retrain, then evaluate on an
   independent population. Never use evaluation failures as training curriculum
   while continuing to claim that same evaluation set is held out.
5. Promote only after larger independent simulator checks and prospective live
   comparisons. Keep the previous policy available for rollback.

An LLM can explain branch evidence and suggest scenarios later. Outcome labels
come from validated simulations and observations, not generated commentary.

## Verified decision curriculum

`rl/label_battler.py` now connects regression review to training. It accepts
completed, replay-verified reviews, archives the engine and policies, and replays
both policy outcomes before accepting labels. On the candidate trajectory it tries
every legal throw/hold action at each eligible decision, continues with the
candidate policy, and verifies that forcing the original action reproduces both
the original score and rating at every position. A branch that fails verification
fails the export. Comparisons with the baseline policy use the same candidate
state, rather than matching decision numbers across divergent battles.

```sh
rl/venv/bin/python rl/label_battler.py \
    rl/runs/loop-001/round-001/review \
    rl/runs/loop-001/round-002/review \
    rl/runs/loop-001/round-003/review-verified \
    --output rl/runs/decision-labels-003

rl/venv/bin/python rl/battle_training_loop.py \
    --run-dir rl/runs/remediation-loop-001 \
    --curriculum rl/runs/decision-labels-003 \
    --exclude-teams rl/runs/loop-001/all_seen_teams.json \
    --team-counts 200,300 --seed 410001 --workers 4
```

The label directory contains a trainer-compatible `throw_dataset.jsonl`, its
feature schema, per-case branch results and summaries, and `exclude-teams.json`.
The exclusions cover **every roster in the source evaluation reports**, not only
the selected regression cases. The loop freezes the curriculum and propagates
these exclusions through screening and confirmation. `--exclude-teams` also
carries rosters forward from previous experiments.

`train_battler.py --curriculum DIRECTORY` mixes these labels with newly generated
broad self-play. Repair examples may occupy at most 25% of the combined positions;
increase training teams if this limit fails. Related repair cases are grouped and
kept entirely in training. Checkpoint validation uses fresh broad-play groups,
whose recorded base choices match the current conservative chain. Repair labels
may come from several archived candidate continuations; they are experimental
off-policy value targets, not validation examples or evidence of deployment gains.

A local opportunity means changing one action improved the final score or rating
under candidate continuation. A costly policy divergence additionally requires
that choosing the baseline's action at that same state improved the result.
These are local counterfactuals, not proof of the earliest global cause of a loss.
Full position reconstruction from real recordings remains a separate step.

The first export produced 567 verified positions from 30 matchups. Single-action
changes improved outcomes in 28 matchups (216 positions). The initial small
60-team mixed training run, `rl/runs/remediation-001`, lost 3.60 percentage points
against the field on fresh evaluation. It was not promoted. Larger bounded rounds
use the existing gates; the presence of repair labels does not relax acceptance.

## Measure whether the feedback examples help

A positive result against the existing player does not establish that adding repair
examples helped. `compare_curriculum.py` trains a control using exactly the captured
broad-play dataset with the appended repair suffix removed. It preserves sample
order and uses the archived trainer, base chain, feature schema and simulator.
Both variants are then compared on the original screening matchups, with identical
teams, moves, seats, opponent styles and energy biases. An unchanged baseline must
reproduce both scores and ratings; missing, duplicate or unpaired cases fail.

```sh
rl/venv/bin/python rl/compare_curriculum.py \
    rl/runs/remediation-loop-001/round-001 \
    --output rl/runs/curriculum-control-001 --workers 4
```

`comparison.json` reports `meanMixedMinusBroad`: positive favors adding the repair
curriculum. It includes per-style gained/lost games, the broad-only result against
the existing baseline, hashes, reproduction commands and logs. This is a controlled
screening diagnostic from one training seed. It reuses the source screening teams;
it is not fresh confirmation or proof that the effect persists across training
seeds. Changing dataset size also changes the optimization trajectory. Live weights
remain unchanged.

## Exploration and distinct play styles

The simulator supplies transitions and outcomes. Player policies and a separate
team-search policy learn from them. The current learner explores isolated
throw/hold alternatives; it does not yet learn complete shield/switch strategies.
A broader loop should:

1. Learn shield and switch choices from the player's observable team context,
   removing the current privileged opponent features first. Allow varied legal
   choices during training and evaluate complete sequences, including delayed
   benefits such as conserving shields or carrying energy into the next matchup.
2. Maintain a population of archived players and opponents. Track behavior such
   as energy banked, shields spent, switches, alignment and sacrifice decisions.
   Use these measurements to retain distinct competitive strategies, with battle
   outcomes as the main objective. Avoid imposing one universal preferred style.
3. Freeze that population while hill-climbing teams, moves and lead order. Retain
   strong diverse teams and counterteams against several players rather than only
   the latest player. Feed that population of teams into the next player round.
4. Freeze separate opponents and teams for independent evaluation. Improvement
   against the training population alone is insufficient for promotion.

Population roles, exploration rates and style measures remain design work. The
current pipeline does not claim to implement population self-play or reinforcement
learning across all battle actions.

The first completed control (`rl/runs/curriculum-control-001`, source: the
200-team remediation round) measured **+0.34 percentage points** for mixed data
relative to broad-only data across six screening conditions. Broad-only gained
about +0.76 points against the existing baseline, versus +1.10 for mixed data.
The effect varied by condition, including a negative result; this one-seed
screening comparison supports further investigation, not a promotion claim.

## Train against a frozen policy population

The 300-team remediation round passed screening and fresh confirmation. Its
confirmation gain was **+2.41 percentage points** against the field, with every
existing gate satisfied. `remediation-loop-001/loop.json` selects the archived
three-stage chain as the offline champion. This does not replace live weights.

`policy_population.py` archives named ordered throw-policy chains, checks their
feature schemas and hashes, and carries all supplied roster exclusions forward.
Duplicate chains are rejected. The archive also fixes the gamemaster, rankings,
shield/switch policy hashes and conservative margin that training must match.

```sh
rl/venv/bin/python rl/policy_population.py \
    --source-run rl/runs/remediation-loop-001/round-002 \
    --member baseline=PokeParty/Resources/throw_policy_r1.json,PokeParty/Resources/throw_policy_r2.json \
    --member earlier=PokeParty/Resources/throw_policy_r1.json,PokeParty/Resources/throw_policy_r2.json,rl/runs/loop-001/round-003/throw_candidate.json \
    --member champion=PokeParty/Resources/throw_policy_r1.json,PokeParty/Resources/throw_policy_r2.json,rl/runs/remediation-loop-001/round-002/throw_candidate.json \
    --exclude-teams rl/runs/remediation-loop-001/all_seen_teams.json \
    --output rl/runs/population-001

rl/venv/bin/python rl/battle_training_loop.py \
    --run-dir rl/runs/population-loop-001 \
    --opponent-population rl/runs/population-001/population.json \
    --curriculum rl/runs/decision-labels-003 \
    --exclude-teams rl/runs/population-smoke-001/all_seen_teams.json \
    --team-counts 200,300 --seed 610001 --workers 4 \
    --base-chain \
    rl/runs/remediation-loop-001/round-002/inputs/throw_base_0.json \
    rl/runs/remediation-loop-001/round-002/inputs/throw_base_1.json \
    rl/runs/remediation-loop-001/round-002/throw_candidate.json
```

Both the single-round runner and the bounded loop accept `--opponent-population`.
They capture the opponent weights and exclude every supplied population roster
from evaluation. During label generation, game assignments rotate deterministically
through the archived opponents and the five existing opponents. If a population
member is identical to the current base, it is not counted twice. Each label's
alternative actions continue against that same opponent. The loop freezes the
archive and all its weight files across rounds. The single-round source snapshot
includes the population loader for reproduction.

`--base-chain` lets the bounded loop continue improving the confirmed offline
champion rather than restarting from live resource weights. Screening and fresh
confirmation still compare against that starting champion and the existing fixed
field; population membership is not a deployment approval or evidence of distinct
styles. The 12-team `population-smoke-001` completed generation, training and all
six screening conditions, verified deterministic replay checks, and rejected its
weak candidate as expected. It is an integration check, not a quality benchmark.

This stage expands training opponents. It does not yet add learned shields or
switches, behavioral style measurements, population-wide promotion tests, or team
hill climbing against the population. Those remain the next steps before claiming
broader strategic exploration.

## Search teams without writing off their potential

`search_population_teams.py` connects bounded team hill climbing to the frozen
player population. It holds a chosen `--pilot` policy fixed and scores candidate
teams against fixed anchor teams under every archived opponent, both seats and
each configured energy bias. Mutations change one species, a legal fast/charged
move, or slot order. A small leading set retains broad performers and per-opponent
specialists. Its scores describe those training matchups, not general team quality.

Team and player ability are coupled. A poor result under one player does **not**
permanently discard a roster. `roster_bank.json` retains every explored variant,
including teams outside the leading set, and stores scores under the exact pilot,
opponent chains, anchors, simulator, margin and bias configuration. `--seed-bank`
carries that bank forward, seeds the next search from its selected teams, and
reuses its anchors. `--revisit` rotates archived variants back into testing without
filtering by their previous scores; the cursor persists across searches. Mutations
supply additional candidates rather than rebuilding all rosters each generation.
One variant per roster occupies the leading set; its other orders/moves stay in
the bank for future retesting.

```sh
# First search and a small end-to-end training check.
rl/venv/bin/python rl/search_population_teams.py \
    --population rl/runs/population-001/population.json --pilot baseline \
    --output rl/runs/team-search-002 --keep 8 --anchors 6 \
    --children 12 --generations 2 --train --train-eval-teams 6

# Retest carried-forward teams with the confirmed player, holding anchors fixed.
rl/venv/bin/python rl/search_population_teams.py \
    --population rl/runs/population-001/population.json --pilot champion \
    --seed-bank rl/runs/team-search-002/roster_bank.json \
    --exclude-teams rl/runs/team-search-prior-teams.json \
    --output rl/runs/team-search-003 --seed 710101 \
    --keep 8 --anchors 6 --children 12 --generations 2 --train --train-eval-teams 6
```

The actual runs snapshot all context files, engine, population, commands and search
source. New searches also snapshot their input bank. The mutation catalog is limited
to species encountered in the initial seeded bootstrap; legal move alternatives
come from the archived gamemaster. `training_teams.json` contains the leading teams
and anchors, and `--train` runs the existing isolated trainer on them against the
same archived population. Every queried roster, imported bank roster and inherited
exclusion is carried into `exclude-teams.json` and excluded from subsequent training
round evaluation. Carry additional earlier evaluation rosters via `--exclude-teams`.

`player_comparison.json` compares exact team variants under different pilot chains
only when anchors, opponents, engine and other battle settings match. The first
matched check retained 152 variants and retested eight teams: changing from the
baseline pilot to the confirmed champion improved two, worsened three and left
three unchanged. This is a training diagnostic, illustrating team/player dependence;
it is not independent evidence of a gain. Tests cover seat accounting, duplicate or
missing games, legal seeded mutations, specialist retention, revisit rotation and
rejecting unmatched player comparisons.

The small 14-team training checks completed but produced weaker policies; none was
promoted. Search teams need to be mixed with broader training before making any
quality claim. Separately, the 200/300-team population rounds completed and were
rejected: field deltas against the confirmed champion were about -0.60 and -0.80
percentage points. The earlier confirmed champion and live weights remain intact.

The supplied search commands perform individual bounded searches. Carrying the
bank forward is explicit with `--seed-bank`; the controller below now automates
that carry-forward between team search and player training. Learned shield/switch
style exploration remains separate work.


## Automatic team/player cycles

`team_player_loop.py` now alternates the two stages for a bounded number of
iterations. It starts from an existing roster bank and an archived pilot. Each
iteration:

1. Carries the complete bank, selected teams, fixed anchors and revisit cursor
   into team search. Search opponents remain the initial frozen population even
   when a newly accepted player becomes the pilot.
2. Preserves the searched training teams exactly and supplements them with fresh
   broad rosters sampled from known-valid bootstrap members. The small searched
   shortlist no longer replaces the entire training population. All broad rosters
   also enter the bank, retaining earlier scores and making them eligible for
   future revisits.
3. Trains against archived policies, then screens the new player on unseen
   rosters. All searched, inherited and training rosters are excluded. Screening
   rosters are then excluded from a separate fresh confirmation.
4. Advances the pilot only if both stages pass the existing gates. Accepted
   chains join the archived training population; original search opponents remain
   fixed for matched comparisons. A rejection keeps the previous pilot, the
   complete roster bank and the candidate artifacts. It does not write off teams.

```sh
rl/venv/bin/python rl/team_player_loop.py \
    --output rl/runs/team-player-loop-001 \
    --population rl/runs/population-001/population.json --pilot champion \
    --seed-bank rl/runs/team-player-smoke-001/iteration-002/roster_bank.json \
    --exclude-teams rl/runs/team-player-smoke-001/all_seen_teams.json \
    --iterations 2 --broad-teams 200 --workers 4
```

`cycle.json` records the selected pilot, latest bank and population, each stage's
status, commands, gains and rejection reasons. It reports `deployment: unchanged`.
Every iteration snapshots the population. All newly queried and evaluated rosters
are carried forward in both the controller exclusions and the exported population.
The controller captures its engine, context, scripts and input bank; changes to
frozen source inputs stop the run. Candidate, engine and captured policy/input
hashes are checked before and after confirmation.

The first two-iteration integration run, `team-player-smoke-001`, used 16 broad
rosters plus 14 searched/anchor teams per iteration and small evaluation sets. Both
players failed screening, so the pilot stayed `champion`. All first-iteration
variants and anchors survived into the second iteration, ending with 246 variants.
These are infrastructure checks, not model-quality benchmarks. Tests exercise
screening rejection, confirmation rejection and successful pilot advancement while
preserving the original search opponents.

The next full-size experiment uses 200 broad teams plus the carried searched
teams. Results remain simulator evidence for throw/hold decisions. This controller
does not yet learn shields or switches, measure emerging behavioral styles, or
establish prospective live battle improvement.

## Improve the override learner before expanding its action space

The first full team/player cycle completed with 200 broad plus 14 searched teams
per iteration. Both candidates were rejected: field scores were about -0.40 and
-0.48 percentage points relative to the confirmed champion. The bank grew to 798
variants, the pilot stayed `champion`, and live weights remained unchanged.

`train_throw.py --objective base-advantage` is an experimental alternative to the
existing `centered` objective, which remains the default. For every legal action it
fits `(Q(action) - Q(base))` to the corresponding rollout rating difference, with
gradients through both the proposed and base action. The model, 39 features, legal
actions, inference interface and override margin stay the same. The conservative
variant includes an exact abstention checkpoint (zero output weights), retained
unless a learned checkpoint improves held-out local decision regret. This fallback
is not evidence of generalization to complete battles.

Models now record held-out override counts: helpful, harmful and neutral, alongside
rating gain and regret. These describe counterfactual rollout labels, not observed
live wins. Tests check the base-relative loss gradient with finite differences,
constant-shift invariance, illegal actions, and exact zero-output abstention.

```sh
rl/venv/bin/python rl/refine_throw_policy.py \
    rl/runs/team-player-loop-001/iteration-002/training \
    --output rl/runs/advantage-refinement-001 \
    --exclude-teams rl/runs/team-player-loop-001/all_seen_teams.json \
    --eval-teams 30 --confirm-teams 60 --workers 4
```

The refinement experiment reuses the exact archived labels and base chain, captures
the new trainer and engine, and compares the new and archived candidates on
identical fresh teams in both seats against the existing field. Baseline scores
and ratings must reproduce between the two reports. Neither source training/search
rosters nor its screening rosters can enter the new screening benchmark. Standard
screening gates and a further fresh confirmation remain required for offline
acceptance; no live weights are written. `refinement.json` records both policies'
summaries, the paired difference, hashes, commands, override diagnostics and gate
failures. Future refinements also export `all_seen_teams.json` for roster exclusion.

The existing controller keeps its original training objective until experiments
justify changing it. Learning shields/switches and adding observable team context
remain future work; changing this loss does not provide those capabilities.


The first refinement completed and failed the normal gates. Across six fresh
conditions, the base-advantage candidate scored -0.60 percentage points against
the champion, versus -0.31 for the archived centered-loss candidate. Its paired
change was -0.28 points. Local decision regret was almost tied (69.97 versus
69.95), so this experiment does not justify switching the default objective.
The new checkpoint made 1,008 held-out local overrides: 61 helpful, 45 harmful,
and 902 neutral under the archived rollout labels. The confirmed champion,
798-variant roster bank, and live weights remain unchanged. The experiment's
consumed rosters were also exported after completion, with a separate provenance
sidecar so the original completed manifest was preserved.

## Observable own-bench context experiment

The experimental throw learner now has 54 features: the original 39 plus an
availability flag and seven fields for each surviving bench slot (presence, HP,
stored energy, fast damage, charged damage, incoming fast damage, charge readiness).
Damage is relative to the opponent currently on screen, using the same opponent
belief as the active player. No opposing bench or unrevealed roster is supplied.

The core `BlindView.ownBench` is optional for existing callers. Nil means unavailable;
[] means known empty. The 3v3 orchestrator supplies only each player's own surviving
bench, in slot order, with HP/energy/stat stages carried from earlier segments.
Bench snapshots stay fixed while a segment runs and refresh at its next boundary.
`BlindTeamContext` extracts the additional values. Swift tests cover missing/empty
state, HP/energy/readiness, and the actual blind callback's own-side snapshot.

`train_battler.py --team-context` requests expanded rollout samples. The experiment
engine can stack a 54-feature stage over existing 39-feature stages, selecting the
exact feature schema from each weight file. Unknown schemas fail loading, and a
context stage with unavailable bench data falls back to its base. The shipped
`ThrowPolicyNet`, bundled weights and live policy remain unchanged and require the
original schema. Existing population archives also retain their uniform feature
schema; this experiment is not automatically promoted into that controller.

```sh
RL_WORKERS=4 rl/venv/bin/python rl/train_battler.py \
    --run-dir rl/runs/team-context-001 --team-context \
    --opponent-population rl/runs/population-001/population.json \
    --exclude-teams rl/runs/team-context-prior-teams.json \
    --teams rl/runs/team-player-loop-001/iteration-002/training_teams.json \
    --train-teams 214 --eval-teams 40 --train-seed 810102 \
    --eval-seeds 1110001,1110002 --sample 25 \
    --base-chain \
    rl/runs/team-player-loop-001/iteration-002/training/inputs/throw_base_0.json \
    rl/runs/team-player-loop-001/iteration-002/training/inputs/throw_base_1.json \
    rl/runs/team-player-loop-001/iteration-002/training/inputs/throw_base_2.json
```

This reuses the previous cycle's exact 14 searched/anchor plus 200 broad teams and
label-generation seed, adding context while preserving the training curriculum.
Its screening seeds are fresh, with all previous consumed rosters excluded. The
12-team `team-context-smoke-001` completed label generation, training and six
screening conditions. All 521 samples had 54 features and available context; the
small model regressed and was not promoted. The larger experiment is the quality
test. Replaying an archived legacy regression with the rebuilt engine reproduced
both policies' scores and ratings exactly.

A matched input ablation is available after training:

```sh
rl/venv/bin/python rl/refine_throw_policy.py rl/runs/team-context-001 \
    --output rl/runs/team-context-ablation-001 \
    --objective centered --mask-team-context \
    --exclude-teams rl/runs/team-context-prior-teams.json \
    --eval-seeds 1120001,1120002 --eval-teams 40
```

`--mask-team-context` keeps the 54-feature architecture and initialization sequence
but zeros the context inputs and their first-layer weight rows. Zero inputs give
those rows zero gradients; the saved rows stay zero so the control also ignores
context at inference. A Python test trains this control and verifies that changing
bench inputs cannot change its first-layer activations. The refinement tool then
compares masked and unmasked players on identical fresh matchups. Its reported
`refined minus original` is **masked minus full-context** in this experiment.
This can distinguish the effect of bench information from simply enlarging the
network. Separate fresh confirmation is still required before accepting a player.

For `team-context-001`, all 175,138 regenerated labels and their original 39-feature
prefixes matched the earlier cycle dataset exactly; only the 15 bench inputs were
added. The check is saved as `paired-label-check.json`. The small masked-input
integration run also completed all paired conditions, with both small policies
failing normal quality gates. It verifies that masking/evaluation works; it does
not establish a benefit from bench context.

The full matched ablation (`team-context-ablation-001`) completed six fresh
conditions. Masking context improved field score by 0.939 percentage points
relative to the full-context candidate. Both lost to the confirmed champion:
masked -0.928 points, full context -1.867 points. Neither passed the normal gates;
no confirmation or promotion followed. This one training seed does not establish
that bench context is unhelpful in general. It shows this training recipe did not
turn the added inputs into a stronger player.

## Roster-disjoint checkpoint validation experiment

The existing local checkpoint split hashes the team-pair key. It keeps a pair's
decisions together, but every one of the 214 rosters in the context dataset occurs
in both training and local validation. The fresh battle evaluation still uses
excluded, unseen rosters; its results above remain valid. The local split may
nevertheless select checkpoints that generalize poorly to new rosters.

`train_throw.py --validation-split roster` now hashes each canonical, sorted
three-member roster independently. Training uses battles with both rosters in
the training partition; validation uses battles with both rosters held out.
Cross-partition battles are excluded from gradient updates and checkpoint
selection. Member order cannot move a roster across partitions. Unrecognized
group keys fail rather than silently allowing leakage. The default remains
`pair`, preserving existing controller behavior and repair-label compatibility.
The saved model records the split and decision counts.

On the archived 175,138-row context dataset this yields 144,409 training decisions
from 194 rosters, 1,355 validation decisions from 20 disjoint rosters, and 29,374
excluded cross-partition decisions. This changes both training membership and
checkpoint selection; it is not an isolated comparison of selection alone. The
smaller validation set also makes local regret noisier. Independent battle
screening and fresh confirmation remain the acceptance criteria.

```sh
rl/venv/bin/python rl/refine_throw_policy.py rl/runs/team-context-001 \
    --output rl/runs/roster-validation-001 \
    --objective centered --validation-split roster \
    --exclude-teams rl/runs/team-context-ablation-001/all_seen_teams.json \
    --eval-seeds 1140001,1140002 --eval-teams 40 --confirm-teams 60 --workers 4
```

This run compares the new full-context checkpoint with the archived full-context
candidate on identical fresh teams, in both seats, while separately assessing
each against the confirmed champion. The source labels, architecture, base chain,
objective and margin are preserved. All previously consumed ablation rosters
are excluded. `refinement.json` records progress and final gates. The persistent
798-variant roster bank and live resources are unchanged.

Tests verify canonical roster separation, exclusion of cross-partition battles,
legacy pair-split compatibility, refusal of unknown group provenance, and a
subprocess training run that records all three decision counts.

`roster-validation-001` completed all six paired conditions. Its candidate improved
field score by 0.497 percentage points over the archived full-context candidate,
but remained 0.897 points below the confirmed champion (the archived candidate
was 1.394 points below on these same teams). Four paired conditions improved and
two regressed. Every head-to-head condition stayed below the required 51%.
All normal gate categories failed, so no confirmation or promotion followed.
Local held-out regret fell from the base's 64.58 to 58.67 rating, with 88 overrides
(8 helpful, 0 harmful, 80 neutral), illustrating why local rollout diagnostics
still need independent battle validation. This remains one training seed.

The next controlled comparison is masked versus full-context learning under this
same roster-disjoint split, excluding `roster-validation-001/all_seen_teams.json`
from future battle screening. No roster has been discarded and no default
training objective, champion, or live weight changed.

## Bench-context ablation with roster-disjoint validation

`refine_throw_policy.py --reference-refinement` can use a completed refinement's
`refined.json` as the paired control while retaining the original verified
training dataset and base chain. It checks the reference's source manifest,
dataset, source candidate, generator and feature schema, then verifies the
reference model and consumed-roster hashes. Its consumed rosters are automatically
excluded, and its screening/confirmation seeds cannot be reused. The output
captures the reference model as `throw_candidate.json` and records its provenance
under `referenceRefinement`; `originalCandidateSHA256` identifies that captured
control. No acceptance status is inherited from the reference.

```sh
rl/venv/bin/python rl/refine_throw_policy.py rl/runs/team-context-001 \
    --output rl/runs/roster-context-ablation-001 \
    --objective centered --validation-split roster --mask-team-context \
    --reference-refinement rl/runs/roster-validation-001 \
    --exclude-teams rl/runs/roster-validation-001/all_seen_teams.json \
    --eval-seeds 1160001,1160002 --eval-teams 40 --confirm-teams 60 --workers 4
```

This compares masked and full-context learners using the same architecture,
initialization seed, archived labels, roster partition, objective and override
margin. Their checkpoint epochs may differ because each is selected on its own
validation regret. `meanRefinedMinusOriginal` means **masked minus full context**.
Both candidates are also measured against the confirmed champion on the same
fresh battle teams. Normal gates and independent confirmation still apply;
neither live weights nor the roster bank are changed.

Reference tests cover capture provenance, carried exclusions, reused seeds,
modified model/exclusion files, incomplete or mismatched source context, and
feature-schema mismatches. The full Python suite passes 70 tests.

`roster-context-ablation-001` completed six fresh paired conditions. Masking
context improved field score by 0.329 percentage points over full context, with
five conditions improving and one regressing. Against the confirmed champion,
masked scored -0.055 points and full context -0.383 points on the same teams.
The masked candidate failed mean-gain, condition-regression and head-to-head
gates (head-to-head range 49.10%–50.71%); no confirmation or promotion followed.
The small mean deficit is not evidence of equivalence or superiority.

`paired-training-check.json` verifies identical feature names, architecture,
objective, margin and split counts between the captured models, and exactly zero
masked context weight rows. Local masked regret was 60.89 versus full context
58.67, despite the masked policy's stronger independent battle result. Both
experiments use one training seed. Neither this run nor the earlier pair-split
ablation supports enabling bench context in the default player, and neither
establishes that roster-aware play cannot help with a different learner.

The next diagnostic step is verified regression review of these refined players:
replay concrete lost games and identify costly throw decisions before choosing
another training change. The current review tool expects single-round training
artifacts, and decision labeling still uses the legacy feature schema, so those
paths need explicit refinement/context support before producing compatible
repair labels. Preserve `roster-context-ablation-001/all_seen_teams.json` as the
next battle-screening exclusion source. The champion, 798-variant bank and live
weights remain unchanged.

## Automatic loss-to-training feedback

The team/player controller now closes the feedback path when `--feedback-cases N`
is nonzero. Each iteration searches with the current pilot while retaining the
entire bank, adds broad training teams, trains against frozen archived players,
screens on excluded fresh rosters, and confirms any screening pass independently.
Only two successful gates advance the offline pilot. After either acceptance or
rejection, the controller exports up to N diverse candidate regressions, replays
both policies exactly, branches every legal throw choice at each eligible
position, and builds an accumulated repair curriculum from verified reviews.
The next iteration passes this curriculum to `train_battler.py` automatically.

Repairs remain training-only and at most 25% of combined positions. All reviewed
evaluation rosters enter future evaluation exclusions. If no regressions exist,
review completes without labels and training continues with any existing
curriculum. Unverified replays, changed artifacts or incompatible feature schemas
stop the cycle rather than publishing invalid labels. Iteration status records
the curriculum consumed/produced, case counts and repair positions. The final
curriculum is retained for inspection. The cycle is bounded to the requested
iterations; it does not keep consuming compute indefinitely.

`training_artifacts.py` normalizes verified training-round and refinement inputs
for review/labeling. Refinements use `refined.json`, their actual screening
conditions, report hashes and `refinement.json` provenance. The Swift decision
labeler now emits the requested feature schema; context candidates receive 54
features, legacy candidates receive 39. Refined-player replay and context-label
generation were verified on three real archived losses: 107 positions with
18 single-action outcome repairs. These are local opportunities, not global
causal explanations. The default controller continues using its compatible
39-feature population; context ablations did not justify changing that default.

`feedback-smoke-001` completed two real iterations with 20 broad teams, four-team
screening and two reviewed losses per iteration. Both small models failed gates.
Round one produced 51 repair positions; round two's captured training manifest
confirms those 51 were mixed with 3,752 fresh broad positions. Its final
accumulated curriculum contains 116 positions. The bank grew from 798 to 902
variants, preserving every old variant and evaluation, with champion unchanged.
`integration-check.json` records these checks. Small integration runs do not
establish player quality. The rebuilt simulator compiles and all 76 Python tests
pass, including feedback after rejection, zero-regression continuation, artifact
mutation guards and feature compatibility.

The larger training cycle uses the preserved smoke-run bank and original
confirmed champion, with every consumed roster excluded:

```sh
rl/venv/bin/python rl/team_player_loop.py \
    --output rl/runs/feedback-loop-001 \
    --population rl/runs/population-001/population.json --pilot champion \
    --seed-bank rl/runs/feedback-smoke-001/iteration-002/roster_bank.json \
    --exclude-teams rl/runs/feedback-smoke-001/all_seen_teams.json \
    --iterations 3 --broad-teams 200 --eval-teams 40 --confirm-teams 60 \
    --keep 8 --children 12 --search-generations 2 --catalog-teams 64 \
    --feedback-cases 6 --seed 1240001 --workers 4
```

Monitor `rl/runs/feedback-loop-001/cycle.json` for the current stage, pilot,
per-iteration gates and curriculum paths. Per-stage logs are under each iteration
directory. To start a later bounded cycle, use a new output directory and fresh
seeds, the completed cycle's population/pilot/bank, and its `all_seen_teams.json`.
Do not overwrite an existing run directory. The current controller reconstructs
repair feedback within each cycle; it does not resume an interrupted process or
import a previous cycle's repair curriculum automatically.

This completes the automatic simulator feedback loop for roster search and
throw/hold learning. Shield/switch learning and live-recording training remain
separate work. No stage changes bundled weights or deploys a live policy.

## Fixed-roster tactical headroom benchmark

`tactical_benchmark.py` selects known losses by the source round's **baseline
chain (the confirmed champion)**, not by its rejected candidate. Selection uses
a fixed seed and round-robin opponent-style/seat strata before any search outcome
is seen. It freezes the exact teams, moves, seat, energy bias, opponent policy,
champion chain, engine and inputs. Rebuilt-engine baseline scores and ratings
must reproduce the archived league outcomes exactly.

The `--tactical-search` simulator mode records eligible throw, shield and switch
decisions for one side. Its four separate searches change only throws, only
shields, only switches, or all three. A beam explores scripts of up to three
chronologically ordered interventions, including initially losing setup actions;
each branch resumes the normal policies between interventions. The opponent's
policy remains unchanged, but reacts normally to changed battle state. Each
category retains the baseline as a fallback and reports its rollout count,
budget exhaustion, completed depth, best sequence and replay trace. Search ranks
win/tie/loss first and final rating second. Enumeration and tie breaking are
deterministic. Switches are limited to existing orchestrator decision seams.

For every case the engine repeats the baseline and separately forces **every
original eligible choice**, checking the entire resulting trace and outcome.
Every category's best script must independently reproduce its trace and outcome.
The Python runner verifies baseline provenance, script order/depth, legal actions,
category boundaries, replay flags and rollout budgets before accepting results.

```sh
rl/venv/bin/python rl/tactical_benchmark.py \
    rl/runs/feedback-loop-001/iteration-003/training \
    --output rl/runs/tactical-benchmark-001 \
    --exclude-teams rl/runs/feedback-loop-001/all_seen_teams.json \
    --cases 16 --depth 3 --width 6 --budget 1600 --seed 1300001
```

`tactical-benchmark-001` completed all 16 cases, covering four opponent styles,
both seats and energy biases 0/10/20. It verified 451 forced-original decisions
and ran 11,160 search branches. With rosters fixed, the reference rescued:

| Changed decisions | Selected losses converted to wins |
| --- | --- |
| Throws only | 12 / 16 |
| Shields only | 12 / 16 |
| Switches only | 15 / 16 |
| Combined | 16 / 16 |

The categories overlap; these counts cannot be added. Three stored combined
winning scripts contain multiple interventions. That alone does not prove each
requires multiple changes, because selection also maximizes final rating.
Case 11 is particularly useful: none of the category-only searches found a win,
while the combined reference won with switch → throw → switch. This is evidence
of coordination within the explored search, not proof that every alternative
single-category strategy loses. That case's full search was independently rerun
and produced byte-identical JSON (`reproducibility-check.json`). No category hit
the rollout cap, though beam pruning can still miss solutions.

These are **privileged diagnostic best responses**, not an observable-state
policy or an unbiased win-rate evaluation. The search ranks exact simulator
outcomes; current shield/switch observations also retain opponent-information
assumptions. `observablePolicyResult` is explicitly null. Search success proves
simulator tactical headroom on these selected losses; it does not establish the
improvement a live bot could obtain. Search failure never proves optimality.
Case selection comes from previously consumed evaluation games, so their rosters
remain reserved in `all_seen_teams.json`; do not reuse them as fresh promotion
evidence after teaching from them.

The rebuilt RL executable compiles, all 80 Python tests pass, and the two-case
smoke benchmark also completed exact replay checks. Tests cover stratified seeded
selection, outcome/trace integrity, action legality, category isolation, rollout
bounds and baseline retention. The existing 1,730-variant roster bank, offline
champion and live resources are unchanged.

The next learner should prioritize switch choices and coordinated continuations,
using these frozen cases as diagnostic fixtures. It must receive sanitized
observable state, then demonstrate improvement on separate fresh rosters and
opponents. The benchmark has not yet trained that learner or changed the
controller's default training recipe.

## Observable switch distillation

The experimental switch student now has a separate 48-feature schema.
`ObservableSwitchObservation` encodes own active/backup HP and energy, known own
stats and move power/cost/readiness, type effectiveness against the opponent's
visible types, shields, a 10%-band opponent HP bar, clock, mandatory replacement
and observed opponent lock state. It never outputs the opponent's moves, energy,
attack/defense/max HP or the simulator's heuristic suggestion. Swift tests change
hidden opponent stats, move power, energy and suggestion while preserving the
visible HP fraction and verify identical inputs. Fainted/missing own slots are
masked. These are simulator-derived observable features, not a live tracker
integration; existing switch-decision seam timing still belongs to the simulator.

Tactical search now records those inputs with switch decisions. `--switch-teacher`
restricts reference search to up to three switch interventions. The best verified
trajectory supplies both changed and unchanged legal switch actions as imitation
targets. This teaches continuation along a searched sequence; it does not yet
jointly train throw or shield choices, so the combined-only benchmark case is
outside its capability. Privileged search supplies targets, never student inputs.

`distill_switch.py` keeps all benchmark fixture rosters in training, then samples
broader games across styles, seats and outcomes, including wins to preserve.
It assigns additional validation rosters before sampling and discards every
cross-partition pairing. Both rosters of each validation game are absent from
training. `train_observable_switch.py` checks this separation again, masks illegal
actions, and trains a 48→64→64→3 classifier with cross entropy (80 Adam epochs,
seed 7). Checkpoint selection minimizes held-out imitation loss. Local accuracy
is teacher agreement, not recovered battle wins or action-value regret.

`--observable-switch-candidate` attaches the student only to league player
`chain2`, on whichever seat it occupies. The distillation evaluation uses the
identical champion throw chain for `chain` and `chain2`, with the existing shield
policy for both. Field opponents keep their existing switches. Only candidate
switch decisions change. Models with another feature schema fail loading.
Fresh 40-team screening and, only after screening passes, fresh 60-team
confirmation use the existing promotion gates. All consumed rosters are carried
in exclusions. No offline archive or live weight is automatically overwritten.
Only this student's switch inputs are sanitized; the rest of the stack retains
its previously documented observation limitations.

The initial 28-game integration run (`switch-distillation-smoke-001`) completed
teacher generation, training and all six four-team screening conditions. Its
smaller initial 33-feature model failed gates (-9.90 percentage points); it was
not promoted. The final schema adds known own stats and move powers before the
larger quality experiment. A rebuilt-engine replay verified the 48-feature
capture and archived champion outcome on benchmark case 11.

```sh
rl/venv/bin/python rl/distill_switch.py \
    rl/runs/feedback-loop-001/iteration-003/training \
    --benchmark rl/runs/tactical-benchmark-001 \
    --output rl/runs/switch-distillation-001 \
    --exclude-teams rl/runs/switch-distillation-smoke-001/all_seen_teams.json \
    --train-cases 512 --validation-cases 96 \
    --eval-teams 40 --confirm-teams 60 --seed 1530001 --workers 4
```

This run teaches the 16 benchmark fixtures plus 512 broader training games and
96 roster-disjoint validation games. `distillation.json` records teaching progress,
captured model/input hashes, local imitation metrics, screening, confirmation
and final gate failures. It does not run the student through the original
throw-only controller or promote it into that population's uniform schema.
The 1,730-variant roster bank and confirmed champion remain preserved.

Validation includes 83 Python tests, 25 focused Swift tests, a successful Xcode
project build, rebuilt release simulator and the concurrency check. Dataset
tests cover roster separation (including forced-training fixtures), illegal
targets, nonfinite inputs and real classifier training. The runtime integration
test above exercises the candidate switch attachment and complete evaluation.

`switch-distillation-001` completed all 624 teaching games and six fresh screening
conditions. Its 4,212 positions split into 3,568 training positions on 67 rosters
and 644 validation positions on 13 disjoint rosters. Held-out teacher agreement
was 66.46%. The student lost 3.633 percentage points against the champion's field
score, with head-to-head scores 44.55%–47.37%, and failed every gate category.
No confirmation or promotion followed. All four opponent styles regressed.

The post-run `learning-audit.json` measures a useful gap on searched trajectories:
the legacy switch network agrees with 89.21% of training teacher choices and
90.84% of validation teacher choices, whereas the new classifier matches only
66.46% of validation choices. The reference changes 385/3,568 training decisions
and 59/644 validation decisions. The old network has richer, partly privileged
inputs, so this comparison cannot by itself attribute failure to the objective.
The current student also omits visible opponent species identity/public matchup
priors and has 50 training input groups with conflicting action targets.
These are diagnostic leads, not demonstrated causes of the battle regression.

The privileged switch search remains much stronger on these teaching scenarios:
it wins 521/528 training games (baseline 188) and 94/96 validation games (baseline
47). Those scenarios were sampled for teaching and are not an unbiased win-rate
estimate. This gap between reference outcomes and student outcomes does not show
that the same gains are achievable with observable inputs or imitation alone.

The next experiment should collect action-outcome targets on student-reached
states, preserve useful observable opponent identity/priors, and test selective
corrections rather than replace every incumbent decision with an imitation
classifier. Any hybrid fallback to the old switch network must retain its
privileged-information limitation explicitly; it cannot be called an observable
policy. Preserve this run's `all_seen_teams.json` for subsequent fresh evaluation.
The 1,730-variant bank, confirmed champion and live weights remain unchanged.

## Public-belief search and learner-state training (2026-11-28)

Implemented a separate controlled experiment in `rl/BeliefSwitchLab.swift`,
`search_training_loop.py` and `train_search_switch.py`. The purpose is to test
whether search can improve decisions using the same public information supplied
to a student, before attempting another incumbent promotion. This experiment
does not replace the archived champion or rebuild/discard the roster bank.

The new observation boundary contains known own stats, moves, HP, energy and
buffs; visible opponent identity, coarse HP, revealed charged moves, shields,
switch-lock status and a last-seen history. A frozen ranked catalog supplies
opponent move/stat priors. It is captured before actual supplied matchups append
their members to the CLI pool. Neither the actual opponent roster nor its true
energy/moves crosses the planner boundary. Student features preserve visible
species/move identities, own stats and public-prior matchup damage (105 inputs).

Search samples possible worlds from that observation and the public catalog,
then evaluates every legal root switch on the same sampled worlds. It averages
terminal win scores before selecting an action; it does not choose separate root
actions after seeing each sample's hidden truth. Known observed faints are
excluded. Ranked moves/stats and broad energy hypotheses are approximate priors,
not a calibrated posterior. Rollouts reset the clock, omit pending fast attacks
and approximate switch timers. This is root-sampled rollout search, not full
POMCP. Simulator switch-seam invocation timing can still depend on engine state.
It is a restricted research task, not a complete live-observation integration.

Both sides use the same public-information charged-move/shield rules and safe
switch baseline. Only the tested side's switch policy changes. The three tested
policies are safe baseline, online search, and trained student. These outcomes
are not comparisons against the richer incumbent bot. Training and evaluation
use actual engine battles, not the analytic preflight described below.

The loop first checks that the optimizer can learn a known analytic mapping on
unseen public inputs. This only verifies the training wiring. It then collects
expected values for every legal action at switch states reached by the behavior
policy, trains a 105→64→64→3 network to predict advantages over the safe baseline,
and collects the next round under that student. It aggregates prior rounds,
keeps both rosters of validation games out of training, masks illegal actions,
and requires predicted advantage greater than 0.05 before overriding the baseline.
Checkpoint selection uses validation regret under sampled action-value labels;
actual fresh-game performance is evaluated separately. Earlier-round value
targets retain their earlier continuation policy, so this is approximate
cost-sensitive dataset aggregation, not a convergence guarantee.

Each run captures its engine, sources, model/input hashes, per-episode public
observations, dense action values, actual learner actions, command log and atomic
`learning.json` status. A standalone query verifies that contradictory hidden
extras leave features and values unchanged. The final runner additionally checks
that changing known own energy changes its features. Fresh evaluation consumes
new roster fields with both team assignments, preserves roster exclusions, and
reports pooled and per-field differences. Shared rosters make those games
correlated; descriptive gains are not an independent-game confidence bound or
an incumbent promotion gate. Small fields may contain species already present
in training; roster separation is not species separation.

```sh
rl/venv/bin/python rl/search_training_loop.py \
    rl/runs/feedback-loop-001/iteration-003/training \
    --output rl/runs/belief-loop-001 \
    --exclude-teams rl/runs/belief-loop-smoke-001/all_seen_teams.json \
    --iterations 2 --train-cases 96 --validation-cases 32 \
    --eval-teams 8 --worlds 8 --seed 1730001
```

`belief-loop-001` completed two rounds on a fixed 96-training/32-validation game
case partition. Round one collected 916 positions; round two added 881 positions
under the first student, including 218 actual overrides. The final aggregated
dataset contains 1,797 positions. Local held-out expected regret fell from
0.09170 to 0.08036, but this did not predict better battle outcomes.

| Fresh field seed | Paired games | Online search minus baseline | Student minus baseline |
| --- | --- | --- | --- |
| 1740001 | 56 | +3.57 percentage points | −7.14 percentage points |
| 1740002 | 56 | +9.82 percentage points | −14.29 percentage points |
| Combined | 112 | +6.70 percentage points | −10.71 percentage points |

The safe baseline scores 50% across both assignments. The equal-information
analytic preflight and hidden-extra checks passed. A subsequent sensitivity
query changed exactly `own_0_energy`; results and actual override counts are in
`learning-audit.json`. The captured runner for this experiment predates automatic
per-field/sensitivity reporting; that audit was computed from its saved outcomes
and captured engine without altering its source hashes. Source teaching cases
can repeat a matchup across old style/bias labels even though this controlled
task uses one safe opponent policy; position count is not unique battle count.

This is evidence that public-belief search can help on this small controlled
field. It is also a failed student transfer experiment. Do not promote the
student or infer that more unchanged iterations will fix it. Next work should
check rollout-state fidelity and sampled advantage calibration, then compare
search and selective learned corrections on larger untouched fields before
connecting this policy to incumbent promotion and team/pilot co-evolution.
The existing 1,730-variant roster bank remains available for later joint tests.

Validation: the release CLI compiles with the new module; 88 Python tests cover
the analytic learning check, conservative action masking, dense target validity,
learner-action preservation and per-field reporting. The real two-round runs
exercise native observation encoding, model loading, public-only search,
student-driven collection and paired evaluation. No app/Core source changed in
this step; the earlier app build and focused Swift results apply to that earlier
revision, not additional checks performed here.

The final reporting/sensitivity implementation also completed
`belief-pipeline-check-001`: two rounds, four training and four validation games,
two sampled worlds and two fresh four-team fields (24 paired games). Both
boundary assertions and automatic per-field reporting passed. This small wiring
check is not a quality benchmark: search varied from −4.17 to +16.67 percentage
points between its fields, and the student regressed on both.

## Search fidelity and direct evaluation checkpoint (2026-11-28)

The next stage tests search itself before spending another round on student
training. `ThreeVThreeBattle` now supports resuming at an elapsed shared battle
time with pending fast attacks and charged-end timing. Switch contexts carry
remaining switch cooldowns and pending-attack timing. The lab serializes those
fields, includes them in its student input schema (now 114 features), and uses
them to resume sampled worlds. Old 105-feature students fail the existing exact
feature-name check rather than silently run with incompatible inputs.

Voluntary root choices now go through the actual orchestrator switch path,
preserving the outgoing attack, quick-swap cost and free charged-end swap rules.
Forced replacements retain their existing switch cooldown. Rollouts also seed
the observer's last-seen history, and later views merge revealed charged moves
instead of erasing earlier knowledge when the resumed engine ledger is empty.
This improves continuation fidelity; it is not a full engine-state checkpoint.
Counter-swap phases, opponent prior moves/stats, unobserved abilities/status and
some stale last-seen state remain approximate. Exact animation/counter tracking
is assumed in this experiment and has not been implemented from live video.

`rl/evaluate_belief_search.py` freezes the engine, inputs and relevant sources,
excludes prior consumed rosters, and compares baseline versus online search on
identical roster pairings and both team assignments. The learner's throw/shield
rules remain constant. Opponents vary across three simple styles: balanced uses
the safe baseline, pressure shields every available charged attack, and patient
waits for its highest-power charged move and shields only below 45% HP. All use
the safe switch heuristic. Search always assumes balanced opponent behavior in
its rollouts; it receives no true opponent-style label.

The predeclared descriptive checkpoint requires at least two percentage points
of pooled score improvement, positive differences on at least three quarters of
the roster fields, a positive pooled difference against every opponent style,
and search p95 at most 100 ms. These are engineering criteria, not a statistical
confidence bound or incumbent promotion. Rosters and pairings are correlated.
Timing uses the monotonic in-process clock around sampled-world search, excludes
process startup/I/O and is measured with two concurrent CLI workers. Device
latency and complete live decision latency still require separate measurement.

The first integration check (`belief-search-fidelity-smoke-001`) completed 72
paired comparisons using two fresh four-team fields and two sampled worlds.
It passed wiring checks but failed field/style replication. The initial larger
run (`belief-search-fidelity-001`) was deliberately interrupted after the
revealed-move-history bug was found. Its consumed rosters remain excluded and
its incomplete results are not used as the corrected version's quality result.

```sh
rl/venv/bin/python rl/evaluate_belief_search.py \
    rl/runs/belief-loop-001 \
    --output rl/runs/belief-search-fidelity-002 \
    --exclude-teams rl/runs/belief-search-fidelity-001/all_seen_teams.json \
    --fields 4 --teams 16 --worlds 16 --workers 2 --seed 1800001
```

This corrected experiment schedules 2,880 paired comparisons (5,760 actual
battles) across four fresh 16-team fields, both assignments and three styles.
The frozen-engine public-boundary audit passes: contradictory hidden extras
leave query bytes unchanged, while known own energy changes features. No
student is trained in this stage, and no incumbent or live weight is promoted.

Validation includes 89 Python tests, 23 orchestrator Swift tests (including
remaining-clock, forced-replacement cooldown and pending-attack timeout cases),
two observable-switch privacy tests, a rebuilt release CLI and a successful
Xcode app build. The concurrency boundary check also passes.

`belief-search-fidelity-002` completed all 2,880 paired comparisons and passed
every predeclared descriptive criterion. Baseline score was 49.64%; online search
scored 60.42%, a **10.78-percentage-point gain** (ties count as half a win).

| Fresh field seed | Paired comparisons | Search minus baseline |
| --- | --- | --- |
| 1800001 | 720 | +12.01 percentage points |
| 1800002 | 720 | +12.08 percentage points |
| 1800003 | 720 | +9.79 percentage points |
| 1800004 | 720 | +9.24 percentage points |

| Opponent style | Paired comparisons | Search minus baseline |
| --- | --- | --- |
| Balanced | 960 | +13.44 percentage points |
| Pressure | 960 | +12.50 percentage points |
| Patient | 960 | +6.41 percentage points |

Across 20,896 search decisions, CLI search latency was 14.94 ms median,
47.66 ms p95 and 73.30 ms maximum. The per-field/style replication and measured
cost justify continuing the search path. They do not establish a champion or
live-play improvement, and differences from earlier experiments cannot isolate
the effect of any one fidelity fix because fields, styles and sample count also
changed. The student-transfer problem remains unresolved. The next gate is a
fair comparison against the incumbent with an explicit observation contract,
followed by selective learned corrections only after validating that reference.
Preserve this run's `all_seen_teams.json` for subsequent untouched evaluation.
The 1,730-variant bank, archived champion and deployed weights are preserved.

## Autonomous improvement campaign (2026-11-28, active)

The user authorized continued investigation while promising directions remain.
This does not establish global optimality when a particular search plateaus.
Retain reproducible improvements, preserve all roster variants, and carry every
consumed evaluation roster into subsequent exclusions. Do not deploy a candidate
on local training metrics or describe a projected policy as the original champion.

`PublicChampionPilot.swift` adapts the archived three-stage throw chain (margin
40), shield net and switch net to a public observation boundary. It reconstructs
own combatants from `KnownCombatantState`, stripping opponent-dependent damage
caches, and recomputes move features against frozen ranked priors. The first
version uses a fixed opponent-energy prior of 40; this is explicitly approximate.
Switch suggestions come from the safe public heuristic. At shield prompts the
incoming move is unavailable: the adapter averages net logits over public move
hypotheses. `ThreeVThreeBattle.publicShieldDecisionHook` supplies own known state,
visible opponent identity/coarse HP/shields, public counts and clock, without
incoming move identity, true opponent energy or opposing IVs. Two new Swift tests
verify cache stripping and prompt invariance to hidden energy/incoming power.

This adapter is a new policy under a different information contract, not an
unchanged replay of the privileged archived champion. Both comparison policies
use the adapter's identical throw/shield policies; only the candidate's switch
selection changes. Search continuations assume the projected champion even when
the real opponent uses another style. Existing safe-baseline students cannot be
combined with this different reference policy without retraining.

An integration control caught an important evaluation limitation. In
`public-champion-search-smoke-001`, one matchup lost from engine seat A under
both team assignments. Therefore team swapping alone is not an adequate
self-play symmetry assertion. Replaying identical games with the score read for
actor A versus actor B produced complementary scores, confirming an engine-seat
effect rather than a scoring complement failure. The evaluator now crosses both
team assignments with both **actual policy seats**, records per-seat results,
requires positive mean gains in both seats, and checks identical champion
self-play controls individually. Earlier research results with the learner
always in engine seat A retain that limitation; their matched comparisons are
not evidence of performance in both seats.

The corrected integration run (`public-champion-search-smoke-002`) completed 192
paired comparisons on two four-team fields and four sampled worlds. Mean score
gain was +4.17 percentage points, including +4.17 points in champion head-to-head
play and in each actual seat. One field regressed and pressure-style gain was
zero, so the quality criteria failed. This small run validates the wiring only.
The public champion switch/throw/shield projection and search also pass a native
query check with contradictory hidden extras, including incoming move identity.

```sh
rl/venv/bin/python rl/evaluate_belief_search.py \
    rl/runs/belief-loop-001 \
    --output rl/runs/public-champion-search-001 \
    --exclude-teams rl/runs/public-champion-search-smoke-002/all_seen_teams.json \
    --fields 4 --teams 10 --worlds 8 --workers 2 --seed 1830001 \
    --champion --styles balanced,pressure,patient,champion
```

This schedules 2,880 paired comparisons including the projected champion as an
opponent, both assignments and both actual seats. The extra seat-positivity gate
was specified before this larger run. Engine, model inputs and relevant sources
are frozen per experiment. Current validation: 92 Python tests, 25 orchestrator
Swift tests, release CLI compilation, Xcode app build and concurrency checks pass.

| Direction | Evidence/status | Next discriminating check |
| --- | --- | --- |
| Public rollout search versus safe baseline | Positive on four fields; originally actor A only | Both-seat stronger-reference evaluation |
| Public-projected champion plus switch search | Integration complete; larger run active | Field/style/seat replication and head-to-head score |
| Search estimate calibration | Pending | Replay a first changed switch with baseline continuation on the actual frozen matchup |
| Public energy/move tracking and conditional priors | Pending | Infer from revealed events, never simulator energy; test against fixed-prior reference |
| Search budget, selectivity and continuation policies | Pending | Fresh-field comparisons with preserved latency and rejected-variant records |
| Transfer to a compact learner | Previous students regressed | Revisit only with a verified observable reference and independent game outcomes |
| Joint roster/pilot specialization | 1,730 variants preserved | Rerank retained rosters under verified pilots without discarding weakly played teams |

No direction in this table is considered exhausted merely because another one
failed, and no unverified candidate replaces the archived or deployed champion.

The larger `public-champion-search-001` run completed 2,880 comparisons. The
projected champion scored 69.27% and unrestricted switch search scored 73.51%
(+4.24 points). All four fields improved (+3.89, +7.78, +4.44, +0.83 points), as
did both actual seats. Head-to-head score against the projected champion was
56.39% over 720 comparisons. Balanced and pressure styles each gained 5.42
points, but patient style regressed 0.28 points, so the full gate **failed**.
Search latency was 14.39 ms median, 44.99 ms p95 and 67.43 ms maximum across
20,505 decisions. Retain this as a promising research reference, not a promotion.

`probe_belief_losses.py` and native `--belief-forced-switches` support diagnostic
single-action counterfactuals. Scripts address an actual own-switch decision
ordinal and fail for invalid/unreached actions. Labels carry that ordinal.
`public-champion-probes-001` selected 12 changed-outcome cases from the consumed
integration fields, reproduced baseline/search outcomes, and verified that
forcing the original action preserves the complete public trajectory. Changing
only the first search intervention, then following the baseline, improved six
cases, left three unchanged and worsened three. In the three neutral-first cases,
later search choices caused the full-search loss. Two high-confidence errors
shared a fully revealed opponent roster, suggesting resource/state modeling
deserves attention. These are outcome-selected, correlated diagnostics, not a
population performance or calibration estimate.

The CLI now supports an intervention budget (`--belief-max-changes`) and a
minimum predicted gain (`--belief-margin-bps`, 500 = 0.05). Defaults preserve the
unrestricted reference. `sweep_belief_search.py` develops variants on consumed
data using complete four-orientation blocks (both assignments × both actors),
replays both archived controls, and requires a zero-budget search to reproduce
the baseline score and complete public trajectory. Its output is explicitly
development data, never confirmation.

```sh
rl/venv/bin/python rl/probe_belief_losses.py \
    rl/runs/public-champion-search-smoke-002 \
    --output rl/runs/public-champion-probes-001 --cases 12 --seed 1840001
rl/venv/bin/python rl/sweep_belief_search.py \
    rl/runs/public-champion-search-001 \
    --output rl/runs/search-selectivity-development-001 \
    --blocks 4 --workers 2 --seed 1850001
```

The selectivity sweep completed 256 cases, with all zero-budget/control replays
passing. One-change search lost 3.91 points to unrestricted search; two-change
search and a 0.20 margin each lost 1.56 points. None met the development
eligibility checks, so none advances to fresh confirmation. This direction's
tested variants are rejected; the reference remains unchanged. The full evaluator
can additionally compare against unrestricted search while retaining the original
projected champion as a separate anchor (`--reference-search`). Current Python
validation is 94 tests; later diagnostic/budget changes affect the CLI only.

Next discriminating experiment: represent uncertainty in previously seen bench
energy and unrevealed charged moves. Current sampled worlds assign zero energy
to seen benches, even though real benches may retain energy; ranked-only unknown
moves also miss the field generator's off-meta moves. First test these prior
changes separately and jointly, with separate random streams preserving the
same sampled roster worlds. A live-compatible public event tracker remains a
further direction; broader sampling alone is not a calibrated posterior.

`belief-prior-development-001` tested three prior variants on the identical 256
development cases used above: seen-bench energy sampled from 0...100, uncertainty
over unrevealed charged moves, and both together. Move sampling respects already
revealed moves and allows at most one off-meta replacement under an approximate
30% task prior. It conditions compatible choices on revealed moves but omits the
opponent's action-selection likelihood, so it is not a calibrated posterior.
Unknown, never-observed benches retain the previous zero-energy assumption.

```sh
rl/venv/bin/python rl/sweep_belief_search.py \
    rl/runs/public-champion-search-001 \
    --output rl/runs/belief-prior-development-001 \
    --blocks 4 --workers 2 --seed 1850001 \
    --variants bench:10000:500:bench,moves:10000:500:moves,both:10000:500:both
```

| Prior variant | Difference versus unrestricted ranked-prior search |
| --- | --- |
| Seen-bench energy uncertainty | −3.52 percentage points |
| Unrevealed move uncertainty | −1.17 percentage points |
| Both | −4.69 percentage points |

All three were rejected on development data; no fresh confirmation follows.
Separate random streams preserve exactly the same sampled roster worlds across
the variants. The native `prior-audit/audit.json` verifies identical roster
samples, public features and reference choices; contradictory hidden extras have
no effect; fully revealed moves are never replaced. The default ranked-prior
query also reproduces the original captured engine's features, legal actions and
sampled values exactly. All archived reference/control outcomes and zero-budget
trajectory controls passed. Python validation remains 94 tests, and the release
CLI compiled successfully. App/Core code did not change in this prior ablation.

The next direction is **public observation tracking**, not wider guesses. An
existing Foundation-only `PokeParty/Engine/OpponentTracker.swift` already keeps
per-opponent energy ranges and fast-move hypotheses from visible timing, charged
prompts/banners and HP drops, retaining energy while benched. Prefer reusing it
and `OpponentCatalog.swift` over inventing a second inference model. Its public
inputs include `opponentIn`, `setRunning`, `opponentThrew`, `moveBanner`, `tick`
and `ourDrop`; outputs include `estimate`, `estimates` and fast-move phase when
the observed drops support it. A read-only export of per-fast-move energy bounds
may help preserve the coupling between fast-move and energy hypotheses.

For the next implementation, preserve these constraints:

- Emit charged-move identity only after the shield decision, not through the
  existing pre-resolution `Battle.moveObserver` callback.
- Feed visible tempo/identity/banners or frame observations to the tracker;
  never substitute simulator energy, IVs or true fast-move identity. The existing
  tracker infers fast moves rather than reading their identifiers from the screen.
- Preserve tracked opponent bench resources and public observer memory when
  resuming sampled worlds. A midgame rollout must not reset its observer to a
  falsely known zero-energy state.
- Keep opponents' reference policies fixed when testing richer learner beliefs,
  and validate gains in both actual simulator seats on fresh fields.
- The evaluator still generates ranked-leading teams (`buildTrios` sorts by pool
  index). Later stress tests should randomize leads or use retained roster-bank
  teams rather than reward an assumption that all real opponents lead that way.

No new prior or selectivity variant was promoted. Unrestricted ranked-prior search
remains the research reference; the original archived champion, 1,730-variant
roster bank and deployed weights remain preserved.

### Public tracker observation bridge and passive replay audit

Added `PublicBattleObservation`, a typed Core stream containing visible field
identities, running-clock ticks, charge starts without move identity, and charge
banners after the shield decision and effects. `ThreeVThreeBattle` forwards it
across replacement/switch segments. It never carries opponent energy, IVs,
fast-move identity or unrevealed moves. The existing privileged `moveObserver`
retains its behavior for other consumers. Hooks default to nil.

`PublicTrackerAudit.swift` connects that stream to the app's real
`OpponentTracker`/`OpponentCatalog`, using screen names and the frozen public
game master/rankings. `--belief-tracker-log PATH` enables passive instrumentation
for the learner's actual seat. No estimate changes either player's decisions.
`OpponentTracker.hypotheses(for:at:)` exports paired fast-move probabilities and
energy bounds, including stored bench energy. The CLI now compiles the shared
name/type readers; catalog edit-distance calls directly use the same packaged
function as the former UI wrapper, with identical semantics.

```sh
rl/venv/bin/python rl/audit_public_tracker.py \
    rl/runs/public-champion-probes-001 \
    --output rl/runs/public-tracker-audit-002
```

All 12 consumed diagnostic cases, covering both actual simulator seats,
reproduce archived scores and complete public decision labels exactly with the
passive observer enabled. Across 422 logged observations, 89 opponent charges
settled into known banners; all hypotheses normalized and stayed within
0...100 energy; 509 comparisons verified that continuously benched opponents
did not accrue energy or evidence. These selected cases validate integration,
not tracker calibration or policy quality. Timing is ideal simulator timing;
OCR misses/delays and HP-drop evidence are not modeled by this audit.

The initial `public-tracker-audit-001` runner failed before executing a native
episode because probe directories are numbered from one. Its manifest records
that failure; the corrected run is `002`. Frozen engines, inputs, source hashes,
commands, traces and archived decision comparisons are retained.

Validation: 27 orchestrator tests pass, including charge/shield/banner ordering,
observer-on/off timeline equality and replacement segment coverage. All 99
Python tests pass, including malformed tracker-history checks; concurrency
checks pass. The release CLI compiles. App builds passed with the new stream;
the final catalog dependency adjustment is also checked with Xcode.

Next: serialize and restore the tracker's public tempo memory at midgame
rollout boundaries, preserving running phase and coupled candidate resources.
Test continuation equivalence across charges and bench returns before using
those hypotheses in sampled worlds. Then compare a learner-only tracked-search
variant against the unchanged research reference on consumed cases, keeping
opponent policies fixed. Only a promising development result warrants fresh
confirmation. This passive bridge is not a trained improvement or a promotion.
