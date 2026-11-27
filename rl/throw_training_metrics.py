"""Validation action selection matching the deployed conservative throw chain."""

import numpy as np


def conservative_actions(values, legal_mask, base_actions, margin):
    """Values use 100-rating units; margin is in rating points, as in throwNetPlayer."""
    rows = np.arange(len(values))
    if margin < 0 or not np.isfinite(margin):
        raise ValueError("override margin must be finite and nonnegative")
    if not np.isfinite(values).all():
        raise ValueError("predicted action values must be finite")
    if np.any(legal_mask[rows, base_actions] <= 0):
        raise ValueError("base action must be legal")
    best = np.where(legal_mask > 0, values, -np.inf).argmax(1)
    improvement = (values[rows, best] - values[rows, base_actions]) * 100
    return np.where(improvement > margin, best, base_actions)
