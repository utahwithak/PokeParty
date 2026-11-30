import copy
import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

from autonomous_battle_training import assess, curriculum_weights, update_scores
from public_battle_ppo import PPO, masked_probabilities, objective


def episodes(agent):
    rng = np.random.default_rng(19)
    result = []
    for i in range(24):
        rows = []
        for kind in ['throw', 'shield', 'switch']:
            x = rng.normal(size=len(agent.names))
            legal = [0, 1] if kind == 'shield' else [0, 1, 2]
            out = agent.forward(x[None])[2]
            mask = np.array([[a in legal for a in range(3)]])
            p = masked_probabilities(out[:, :3], mask)[0]
            action = int(rng.choice(3, p=p))
            rows.append(dict(x=x.tolist(), a=action, lp=float(np.log(p[action])), value=float(out[0, 3]),
                             input=dict(kind=kind, legal=legal)))
        result.append(dict(featureNames=agent.names, transitions=rows, score=[0, .5, 1][i % 3]))
    return result


class PublicBattlePPOTests(unittest.TestCase):
    def test_masking_forbids_illegal_actions_and_is_numerically_stable(self):
        p = masked_probabilities(np.array([[1000., 2000, -1000]]), np.array([[1, 0, 1]], dtype=bool))
        np.testing.assert_array_equal(p, [[1, 0, 0]])
        with self.assertRaisesRegex(ValueError, 'invalid'):
            masked_probabilities(np.zeros((1, 3)), np.zeros((1, 3), dtype=bool))

    def test_clipped_policy_value_and_entropy_gradient_matches_finite_difference(self):
        out = np.array([[.2, -.1, .3, .2], [.3, .2, -.4, -.2], [-.2, .3, .1, .4]])
        legal = np.array([[1, 1, 0], [1, 1, 1], [0, 1, 1]], dtype=bool)
        actions = np.array([0, 2, 1])
        p = masked_probabilities(out[:, :3], legal)
        old = np.log(p[np.arange(3), actions]) - np.array([.4, -.4, .01])
        advantages, returns = np.array([1., -1, .5]), np.array([1., 0, -1])
        _, gradient, stats = objective(out, legal, actions, old, advantages, returns)
        self.assertGreater(stats['clipFraction'], 0)
        for index in np.ndindex(out.shape):
            plus, minus = out.copy(), out.copy()
            plus[index] += 1e-6
            minus[index] -= 1e-6
            numerical = (objective(plus, legal, actions, old, advantages, returns)[0] -
                         objective(minus, legal, actions, old, advantages, returns)[0]) / 2e-6
            self.assertAlmostEqual(gradient[index], numerical, places=7)
        self.assertEqual(gradient[0, 2], 0)

    def test_all_three_heads_learn_from_terminal_rewards(self):
        agent = PPO(['a', 'b'], hidden=8)
        before = copy.deepcopy(agent.params)
        metrics = agent.update(episodes(agent), epochs=2, batch_size=24)
        self.assertEqual(metrics['decisionsByKind'], dict(throw=24, shield=24, switch=24))
        self.assertGreater(metrics['updates'], 0)
        self.assertTrue(any(not np.array_equal(a, b) for a, b in zip(before, agent.params)))
        self.assertTrue(all(np.isfinite(p).all() for p in agent.params))

    def test_policy_gradient_increases_actions_with_positive_outcomes(self):
        agent = PPO(['constant'], hidden=8)
        x = np.ones((1, 1))
        out = agent.forward(x)[2]
        p = masked_probabilities(out[:, :3], np.ones((1, 3), dtype=bool))[0]
        data = []
        for action in [0, 1, 2] * 32:
            row = dict(x=[1.], a=action, lp=float(np.log(p[action])), value=float(out[0, 3]),
                       input=dict(kind='throw', legal=[0, 1, 2]))
            data.append(dict(featureNames=agent.names, transitions=[row], score=1 if action == 1 else 0))
        agent.update(data, epochs=3)
        new_p = masked_probabilities(agent.forward(x)[2][:, :3], np.ones((1, 3), dtype=bool))[0]
        self.assertGreater(new_p[1], p[1])

    def test_checkpoint_restores_optimizer_rng_and_exact_next_update(self):
        agent = PPO(['a', 'b'], hidden=8)
        agent.update(episodes(agent), epochs=1)
        with tempfile.TemporaryDirectory() as directory:
            model, state = Path(directory) / 'policy.json', Path(directory) / 'optimizer.json'
            agent.save(model, state)
            restored = PPO.load(model, state)
            batch = episodes(agent)
            self.assertEqual(agent.update(batch), restored.update(batch))
            for a, b in zip(agent.params, restored.params):
                np.testing.assert_array_equal(a, b)
            self.assertEqual(json.loads(model.read_text())['teacherActions'], False)

    def test_rejects_off_policy_logs_illegal_actions_and_nonfinite_features(self):
        agent = PPO(['a', 'b'], hidden=8)
        original = episodes(agent)
        changed = copy.deepcopy(original)
        changed[0]['transitions'][0]['lp'] += .1
        with self.assertRaisesRegex(ValueError, 'frozen policy'):
            agent.update(changed)
        changed = copy.deepcopy(original)
        changed[0]['transitions'][1]['a'] = 2
        with self.assertRaisesRegex(ValueError, 'trajectory'):
            agent.update(changed)
        changed = copy.deepcopy(original)
        changed[0]['transitions'][0]['x'][0] = float('nan')
        with self.assertRaisesRegex(ValueError, 'trajectory'):
            agent.update(changed)

    def test_teacher_targets_are_not_used(self):
        first, second = PPO(['a'], hidden=8), PPO(['a'], hidden=8)
        data = episodes(first)
        poisoned = copy.deepcopy(data)
        for game in poisoned:
            game['trueOpponentStyle'] = 'forbidden'
            for row in game['transitions']:
                row.update(v=[1000, -1000, 999], y=2, c=2)
        self.assertEqual(first.update(data), second.update(poisoned))
        for a, b in zip(first.params, second.params):
            np.testing.assert_array_equal(a, b)

    def test_curriculum_targets_training_weaknesses_with_uniform_floor(self):
        opponents = [dict(id=s) for s in ['easy', 'hard', 'new']]
        p = curriculum_weights(opponents, dict(easy=1., hard=0.))
        self.assertAlmostEqual(sum(p), 1)
        self.assertGreater(p[1], p[2])
        self.assertGreater(p[2], p[0])
        self.assertTrue(all(x >= .5 / 3 for x in p))
        scores = update_scores(dict(easy=.5), [dict(opponent='easy', score=0), dict(opponent='easy', score=1)])
        self.assertEqual(scores, dict(easy=.5))

    def test_screen_gate_rejects_style_regressions_despite_mean_gain(self):
        rows = [dict(seed=seed, actor=actor, style=style, candidate=.75 if style != 'patient' else .4, champion=.5)
                for seed in [1, 2] for actor in [0, 1] for style in ['balanced', 'pressure', 'patient', 'champion']]
        result = assess(rows, .6)
        self.assertGreater(result['meanGain'], .02)
        self.assertFalse(result['passed'])
        self.assertFalse(result['checks']['noStyleLossOverTwoPoints'])


if __name__ == '__main__':
    unittest.main()
