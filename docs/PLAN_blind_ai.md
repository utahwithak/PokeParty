# Blind AI player

Goal: one AI player that decides every call (throw / shield / switch / farm) from what the screen shows, trained by
battling other players in the simulator, then used live by the practice battler and the coach.

## Why "blind"
The simulator's players saw everything: the opponent's exact energy, its moves and back line. The live bot gets an
energy estimate (OpponentTracker's upper count, ~+25 on recordings), charged moves only once thrown (the rest guessed
from the meta moveset), and opponents only once they're out. The shield and switch nets were trained against that
all-seeing play, and throw / bait decisions were never learned at all (ActionLogic, all-seeing).

## Steps
1. **Blind simulator** — done (2026-11-22).
   - `Battle.actionChooser` (per side): replaces `ActionLogic` for that side's turn decision; `Battle.moveObserver`.
   - `ThreeVThreeBattle.blindPlayers` / `blindMoveGuess` / `blindEnergyBias`: a blind side gets a `BlindView`
     — the opponent as believed (thrown charged moves + guess, energy + bias) — via `BlindLedger`
     (moves thrown per member, members seen, across segments).
   - `Engine/ThrowRules.swift`: the live advisor's throw rules (ActionLogic + Cramorant, farm down, KO race,
     finisher, not-worth-waiting, undercharge), moved out of `BattleAdvisor.charge` so the sim and the live bot share
     them. Each rule switchable (`ThrowRules.Rules`). Live calls unchanged (checked on 5 recordings).
2. **League** — done: `rl/generate ../Core/bench/data 150 data --blind-league N [--seed] [--bias B] [--offmeta P]
   [--players a,b,…]`. Round robin, both seats and both team assignments; every player uses the same learned
   shield + switch nets, so only throws differ. ~1 s for 30 teams × 5 players (17k games).
3. **Teacher + net (throws)** — done (2026-11-22), see "Throw net" below. Shield / switch / farm heads on blind
   features still to do (their nets read the true opponent energy in the sim).
4. **Live** — the net for instant calls, rollouts for close ones; score every version on the recordings.

## Baseline results (30 teams, 1740 games per pairing, seed 777)
| setting | engine vs engine-blind | engine vs rules-blind | engine-blind vs rules-blind | rules-blind vs nuke / spam |
|---|---|---|---|---|
| meta movesets, exact energy | 50.0% (identical play) | 50.9% | — | — |
| 30% off-meta, exact energy | 49.9% | 50.1% | 50.3% | 61.8% / 63.3% |
| 30% off-meta, energy +25 | 52.6% | 52.8% | 49.6% | 56.3% / 60.3% |

- Hidden charged moves cost almost nothing; a wrong energy estimate costs ~3 points (and 3–6 against simple players):
  **the opponent energy estimate is worth more than moveset knowledge.**
- The advisor's extra rules are about even with the plain engine in the sim. Leave-one-out vs engine (meta movesets,
  exact energy): without farm down 52.2% (engine's win rate: rule helps), without finisher 51.7% (helps), without KO
  race 49.1% (hurts ~2), without not-worth-waiting 48.0% (hurts ~3). Small effects, near noise; re-check under
  bias before changing live rules.
- Still all-seeing in the sim: shield net features (attacker energy after the throw) and switch net features
  (opponent energy) use the true values, and opponent stats/IVs are the true ones. The opponent's fast move is
  treated as known.

## Throw net (step 3)
- Features: `Engine/ThrowObservation.swift` (39, blind: own state in full, opponent as believed, counts left);
  canonical actions hold / cheaper move / dearer move. `ThrowPolicyNet` predicts each action's value.
- Teacher: `rl --throw-gen N [--seed] [--sample P%] [--bias-center C] [--base-throw a.json,b.json --base-margin M]`
  — at sampled decisions of the labelled side, replays the game once per legal action (the base's own action reuses
  the base game: replays are deterministic, spot-checked). Opponents rotate rules / engine-blind / nuke / spam /
  base; energy error per game is C±10 (C = 25, the live tracker's). ~100k decisions in 10–14 s.
- Trainer: `rl/train_throw.py` — **value regression, not imitation** (the teacher knows the hidden truth; predicting
  each action's value from blind features and taking the best averages over what's hidden correctly). Targets
  centred per decision; checkpoint by validation regret.
- Two lessons:
  1. *Greedy on one-step values compounds*: labels are "this action, then the base plays on", so "hold" looks
     nearly free; a net acting on them every turn held too much (27% vs the field). Fix: **conservative
     improvement** — play the base, switch to the net's pick only when it predicts more than a margin (40 rating)
     better; each expert-iteration round sits on the previous one (`--throw-chain a,b`).
  2. *Train on the deployment's estimate error*: trained with errors 0–40 it learned to discount the estimate and
     lost when energy was exact; trained around +25 (live) it is robust from 0 to +40.
- Results (held-out teams seed 9090, 40 teams, 3120 games per pairing, 30% off-meta, energy +25), chain margin 40:

  | round | vs rules-blind | vs engine (all-seeing) | base regret → net regret |
  |---|---|---|---|
  | r1b (over rules) | 54.4% | 48.8% | 57 → 52 |
  | **r2 (over r1b)** | **61.6%** | **54.9%** | 79 → 66 |
  | r3 (over r2) | 61.7% | 54.7% | 65 → 63 (plateau) |

  r2 across energy error 0 / 10 / 40: vs engine 54.5 / 55.5 / 53.0%, vs rules 54.3 / 58.5 / 61.2%, vs nuke and
  spam 64–69%. **Ship r2** (`rl/data/throw_policy_r1b.json` + `throw_policy_r2.json`, margin 40).

## Step 4: live + team finding (2026-11-22)
- `LearnedThrow` (Engine/ThrowObservation.swift): ThrowRules' call refined by the bundled nets
  (Resources/throw_policy_r1.json = r1b, r2), margin 40; skips the nets when the opponent's energy isn't tracked.
  `BattleAdvisor.learnedThrow` (default `.bundled`) → live HUD calls / the bot; reasons read "net: hold (+66 over …)".
  Replay: `bin/replay … --throw-nets a.json,b.json` (no app bundle there).
- Recordings: agreement with the human's throws 159→156 of 253 — not a quality measure (the user: "I'm not a great
  player"); judge by the league / live results instead.
- "Hold over a lethal throw" overrides (≈20 of 66 on recordings) are right in the sim: the chain beats a variant
  that never makes them 51–52% (it banks fast moves before the KO when safe).
- Team finding: `TeamFinder` / `TeamOptimizer` take `learnedThrows: Bool = false` (`applyLearnedThrows`, both sides,
  energy error +25). Cost ×1.4 CPU (blind players skip turns with nothing affordable). UI toggle not wired (the
  Team Finder model / views had uncommitted work in progress).
- `rl --throw-rank N --rank-a X --rank-b Y`: rankings are very sensitive to how battles are played (Spearman, 80
  teams): engine vs engine with +25 energy error 0.90; engine vs rules 0.71; rules vs learned 0.57; engine vs
  learned 0.53 (top-5 overlap 0); engine vs nuke 0.46. Teams that profit from patient play rise (Talonflame +
  2 Gourgeist 67→10). Which play the finder should assume (own side learned, field like the ladder?) is open.

## Live energy-estimate error (2026-11-22)
- The "+25" was the *surplus* at their throws (upper count − the thrown move's cost), which includes energy opponents
  really banked. Across 170 named throws on the recordings: 5th / 10th / 25th / 50th percentile 0 / 8 / 15 / 25;
  only 4% negative (count short), 14% within 0–9. A uniform +25 overestimate would leave almost nothing below 25, so
  the real error is small (≈0–15); without ground truth in the recordings it can't be calibrated further.
- Retrained the throw chain around +10 (errors 0–20; `--bias-center 10`, two rounds): head to head with the +25 chain
  52.0% / 51.3% / 49.7% at error 0 / 10 / 25, vs engine and rules within ±1 of it. Shipped as
  Resources/throw_policy_r1/r2.json (rl/data/throw_policy_c10r1/r2.json); the +25 pair stays in rl/data.
