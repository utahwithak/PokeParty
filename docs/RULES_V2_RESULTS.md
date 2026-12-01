# Corrected-rule training results

The bounded `gbl-rules-v2-001` job completed all three rounds on November 30,
2026. It generated 1,000 coach games and 6,000 improvement games, producing
47,999 counterfactual decision labels with zero replay-prefix mismatches.
All three improvement candidates failed screening. `round-000.json`, the fresh
coach clone, remains the research champion. No model was deployed to the app.

Each screen used the same 480 paired games for candidate and retained policy;
fields differed between rounds. Scores include half credit for draws.

| Round | Candidate score | Retained score | Difference | Result |
| --- | --- | --- | --- | --- |
| 1 | 63.12% | 68.85% | -5.73 pp | Rejected |
| 2 | 61.67% | 70.42% | -8.75 pp | Rejected |
| 3 | 63.44% | 69.69% | -6.25 pp | Rejected |

No confirmation stage ran because no candidate passed screening. These are
simulator selection results, not a confidence interval or live-game performance.

## Actual action use

A separate 128-game probe (seed 6,000,101; both sides and four styles) measured
the retained clone and each candidate on identical game inputs. For the clone:

- 1,419 holds among 2,225 affordable charged-move decisions.
- 88 cheaper throws with the expensive move ready and opposing shields remaining.
- 243 shields among 562 shield decisions.
- 345 voluntary switches among 1,742 opportunities.

This establishes that these actions are represented and selected. Holds are
compatible with farming; cheaper throws are compatible with baiting. Counts do
not establish good timing or strategic intent. This probe uses historical held-out
rosters and is not an untouched external validation set. The bundled app model
was not replaced, so these research counts do not describe its HUD behavior.

## Why the candidates were rejected

Round two's reconstructed value fit overestimated its overrides on held-out
replay labels: predicted gain averaged +0.0587, versus +0.0041 realized. Throw
overrides averaged -0.0074 realized gain; shield overrides -0.0278; switch
overrides +0.0151. These values are per-decision replay-score differences, not
complete-game win-rate changes. They are descriptive and were not used to select
new settings. Shield counts were especially small (18 overrides).

The final candidate likewise had a negative held-out override result (-0.002),
and lost 6.25 percentage points in complete-game screening. The evidence points
to weak value estimates and cumulative policy changes, rather than absent hold
or switch actions. More rounds with the same settings are not justified by these
results. The next experiment should isolate decision types, assess calibration
on reserved games, and compare limited overrides against the retained policy
before distilling a full replacement.

Raw action counts, hashes, paired-probe scores, the round-two diagnostic and
training history are saved in [rules-v2-actions-001.json](rules-v2-actions-001.json).
The full frozen run remains in `rl/experiments/gbl-rules-v2-001`; see
[RULES_V2_TRAINING.md](RULES_V2_TRAINING.md) for configuration and controls.
