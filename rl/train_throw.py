#!/usr/bin/env python3
"""Learned throw policy for blind play (docs/PLAN_blind_ai.md, step 3).

Value regression, not imitation: the rollout teacher knows the hidden truth (the opponent's real moves and energy),
the net only sees blind features (ThrowObservation), so it is trained to predict each action's rollout value and
the player takes the best legal one — that averages over what's hidden correctly, where imitating the privileged
teacher's argmax would not.

Targets are centred per decision (value minus the mean over the legal actions): the game's outcome is mostly the
teams, the decision only moves it by the differences. Masked MSE over legal actions; the checkpoint with the lowest
validation regret (rating left on the table vs the rollout-best action) is kept.

    python3 train_throw.py data/throw_dataset.jsonl [out.json]
"""
import argparse
import json
from pathlib import Path

import numpy as np
from throw_training_metrics import base_advantage_loss, conservative_actions, override_metrics, validation_split

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("dataset", type=Path, nargs="?", default=Path("data/throw_dataset.jsonl"))
parser.add_argument("output", type=Path, nargs="?")
parser.add_argument("--selection-margin", type=float,
                    help="select checkpoints using conservative overrides at this rating margin")
parser.add_argument("--objective", choices=["centered", "base-advantage"], default="centered",
                    help="experimental base-relative objective; centered preserves the existing trainer")
parser.add_argument("--mask-team-context", action="store_true", help="54-feature control: train with own-bench features disabled")
parser.add_argument("--validation-split", choices=["pair", "roster"], default="pair",
                    help="experimental roster split excludes held-out rosters from all training battles")
args = parser.parse_args()
if args.selection_margin is not None and (args.selection_margin < 0 or not np.isfinite(args.selection_margin)):
    parser.error("selection margin must be finite and nonnegative")
DATA = args.dataset
META = DATA.parent / "throw_meta.json"
OUT = args.output or DATA.parent / "throw_policy.json"

HIDDEN = 64
ACTIONS = 3
EPOCHS = 60
BATCH = 2048
LR = 1e-3
SEED = 7
rng = np.random.default_rng(SEED)

names = json.loads(META.read_text())["featureNames"]
xs, masks, vals, chosen, keys = [], [], [], [], []
with DATA.open() as f:
    for line in f:
        r = json.loads(line)
        xs.append(r["x"])
        m = np.zeros(ACTIONS, dtype=np.float32)
        m[r["legal"]] = 1
        masks.append(m)
        v = np.zeros(ACTIONS, dtype=np.float32)
        for a, val in zip(r["legal"], r["v"]):
            v[a] = val
        vals.append(v)
        chosen.append(r["c"])
        keys.append(r["g"])

X = np.asarray(xs, dtype=np.float32)
M = np.asarray(masks, dtype=np.float32)
V = np.asarray(vals, dtype=np.float32)
C = np.asarray(chosen, dtype=np.int64)
assert X.shape[1] == len(names), "feature count mismatch with throw_meta.json"
context_start = names.index("own_bench_known") if "own_bench_known" in names else None
if args.mask_team_context:
    if context_start is None:
        parser.error("mask-team-context requires the own-bench feature schema")
    X[:, context_start:] = 0
mean = (V * M).sum(1, keepdims=True) / M.sum(1, keepdims=True)
T = (V - mean) * M / 100.0          # centred, in units of 100 rating

train, val = validation_split(keys, args.validation_split)
if not train.any() or not val.any():
    parser.error("validation split requires nonempty training and validation decisions")
split_summary = dict(mode=args.validation_split, trainingDecisions=int(train.sum()),
                     validationDecisions=int(val.sum()), excludedDecisions=int((~(train | val)).sum()))
print(f"Validation split: {split_summary}")
Xtr, Mtr, Ttr, Ctr = X[train], M[train], T[train], C[train]
Xva, Mva, Vva, Cva = X[val], M[val], V[val], C[val]
best_v = np.where(Mva > 0, Vva, -np.inf).max(1)
stakes = best_v - np.where(Mva > 0, Vva, np.inf).min(1)
print(f"{len(Xtr)} train / {len(Xva)} val decisions ({len(set(keys))} games, {X.shape[1]} features); "
      f"{(stakes >= 25).mean():.0%} with stakes >= 25")

def regret_of(pick):
    return float((best_v - Vva[np.arange(len(Vva)), pick]).mean())

def legal_pick(pref):
    return np.where(Mva > 0, pref, -np.inf).argmax(1)

print(f"reference regrets: base policy {regret_of(Cva):.2f} | always hold {regret_of(np.zeros(len(Vva), int)):.2f} | "
      f"cheapest {regret_of(legal_pick(np.tile([0, 2, 1], (len(Vva), 1)))):.2f} | "
      f"dearest {regret_of(legal_pick(np.tile([0, 1, 2], (len(Vva), 1)))):.2f}")

def init_layer(fan_in, fan_out):
    return (rng.normal(0, np.sqrt(2 / fan_in), (fan_in, fan_out)).astype(np.float32),
            np.zeros(fan_out, dtype=np.float32))

W1, b1 = init_layer(X.shape[1], HIDDEN)
W2, b2 = init_layer(HIDDEN, HIDDEN)
W3, b3 = init_layer(HIDDEN, ACTIONS)
if args.mask_team_context:
    W1[context_start:, :] = 0  # Remains zero under zero-input gradients, including at inference.
params = [W1, b1, W2, b2, W3, b3]

def forward(x):
    h1 = np.maximum(x @ W1 + b1, 0)
    h2 = np.maximum(h1 @ W2 + b2, 0)
    return h1, h2, h2 @ W3 + b3

def grads(x, t, mask, base):
    h1, h2, q = forward(x)
    if args.objective == "base-advantage":
        loss, dq = base_advantage_loss(q, t, mask, base)
    else:
        err = (q - t) * mask
        n = mask.sum()
        loss = float((err ** 2).sum() / n)
        dq = 2 * err / n
    g3 = h2.T @ dq; c3 = dq.sum(0)
    dh2 = (dq @ W3.T) * (h2 > 0)
    g2 = h1.T @ dh2; c2 = dh2.sum(0)
    dh1 = (dh2 @ W2.T) * (h1 > 0)
    g1 = x.T @ dh1; c1 = dh1.sum(0)
    return loss, [g1, c1, g2, c2, g3, c3]

def val_regret():
    _, _, q = forward(Xva)
    pick = legal_pick(q) if args.selection_margin is None else conservative_actions(q, Mva, Cva, args.selection_margin)
    return regret_of(pick)

if args.selection_margin is not None:
    print(f"Checkpoint selection: conservative policy, override margin {args.selection_margin:g} rating")

m = [np.zeros_like(p) for p in params]
s = [np.zeros_like(p) for p in params]
step, best, best_params = 0, np.inf, None
if args.objective == "base-advantage" and args.selection_margin is not None:
    # A zero-output stage is an exact abstention under the conservative selector.
    # Keep it unless a learned checkpoint improves local held-out regret.
    best, best_params = regret_of(Cva), [p.copy() for p in params]
    best_params[-2].fill(0)
    best_params[-1].fill(0)
for epoch in range(1, EPOCHS + 1):
    order = rng.permutation(len(Xtr))
    total = 0.0
    for i in range(0, len(order), BATCH):
        idx = order[i:i + BATCH]
        loss, g = grads(Xtr[idx], Ttr[idx], Mtr[idx], Ctr[idx])
        total += loss * len(idx)
        step += 1
        for k, (p, gk) in enumerate(zip(params, g)):
            m[k] = 0.9 * m[k] + 0.1 * gk
            s[k] = 0.999 * s[k] + 0.001 * gk * gk
            p -= LR * (m[k] / (1 - 0.9 ** step)) / (np.sqrt(s[k] / (1 - 0.999 ** step)) + 1e-8)
    r = val_regret()
    if r < best:
        best, best_params = r, [p.copy() for p in params]
    if epoch % 10 == 0 or epoch == 1:
        print(f"epoch {epoch:3d}  loss {total / len(Xtr):.4f}  val regret {r:.2f}")

W1, b1, W2, b2, W3, b3 = best_params
print(f"\nbest checkpoint: val regret {val_regret():.2f} rating per decision")
OUT.write_text(json.dumps({
    "featureNames": names, "hidden": HIDDEN, "valRegret": round(best, 3),
    "selectionMargin": args.selection_margin, "objective": args.objective, "maskedTeamContext": args.mask_team_context,
    "validationSplit": split_summary,
    "overrideValidation": override_metrics(forward(Xva)[2], Mva, Cva, Vva, args.selection_margin)
        if args.selection_margin is not None else None,
    "greedyValRegret": round(regret_of(legal_pick(forward(Xva)[2])), 3),
    "W1": W1.tolist(), "b1": b1.tolist(), "W2": W2.tolist(), "b2": b2.tolist(),
    "W3": W3.tolist(), "b3": b3.tolist(),
}))
print(f"wrote {OUT}")
