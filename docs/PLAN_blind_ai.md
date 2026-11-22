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
2. **League** — done: `rl/generate ../bench/data 150 data --blind-league N [--seed] [--bias B] [--offmeta P]
   [--players a,b,…]`. Round robin, both seats and both team assignments; every player uses the same learned
   shield + switch nets, so only throws differ. ~1 s for 30 teams × 5 players (17k games).
3. **Teacher + net** — next: determinized rollouts (hidden moves / energy sampled) label throw / hold / farm at each
   decision of a blind player; train a multi-head net (throw, shield, switch, farm) on blind features; expert
   iteration with a best-by-duel guard (PPO lost to EXIT here before: rl-selfplay-ppo).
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
