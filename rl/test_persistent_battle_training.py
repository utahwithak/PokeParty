import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import coach_iteration as ci
from persistent_battle_training import Learner, advance, checkpoint_population, initialize, training_games
from public_battle_ppo import masked_probabilities
from test_public_battle_ppo import episodes


class PersistentBattleTrainingTests(unittest.TestCase):
    def test_initialization_opens_exploration_without_discarding_value_predictions(self):
        model = ci.Net(['coach_action_0', 'coach_action_1', 'coach_action_2'], hidden=8)
        for value in model.p:
            value[:] = 0
        model.p[0][:3, :3] = np.eye(3)
        model.p[2][:3, :3] = np.eye(3)
        model.p[4][:3, :3] = np.eye(3) * 12
        model.p[4][:3, 3] = .3
        x = np.eye(3)[np.arange(60) % 3]
        legal = np.ones_like(x, dtype=bool)
        expected_value = model.forward(x)[2][:, 3].copy()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'model.json'
            model.save(path, 'test')
            initial, diagnostic = initialize(path, (x, legal), .75, 42)
            p = masked_probabilities(initial.forward(x)[2][:, :3], legal)
            self.assertAlmostEqual(p.max(axis=1).mean(), .75, places=8)
            self.assertAlmostEqual(diagnostic['meanMaximumProbability'], .75, places=8)
            np.testing.assert_allclose(initial.forward(x)[2][:, 3], expected_value)

    def test_training_covers_scripted_peers_and_archive_with_both_seats(self):
        games = training_games(list(range(20)), 128, 19, ['peer-a', 'peer-b'], ['archive-a'])
        self.assertEqual(len(games), 128)
        scripted = [g for g in games if 'opponentPolicy' not in g]
        self.assertEqual(len(scripted), 64)
        self.assertEqual(set(g['style'] for g in scripted), set(ci.STYLES))
        self.assertEqual(sum(g.get('opponentPolicy') == 'archive-a' for g in games), 32)
        for a, b in zip(games[::2], games[1::2]):
            self.assertEqual(a['actor'], 0)
            self.assertEqual(b['actor'], 1)
            self.assertEqual(a['teams'], b['teams'])
            self.assertEqual(a['seed'], b['seed'])

    def test_learner_checkpoint_preserves_rules_and_continues_optimizer_exactly(self):
        learner = Learner(['a', 'b'], hidden=8)
        learner.update(episodes(learner), epochs=1, entropy=.03)
        with tempfile.TemporaryDirectory() as directory:
            policy, optimizer = [Path(directory) / name for name in ['policy.json', 'optimizer.json']]
            learner.save(policy, optimizer)
            lineage = dict(policy='old', optimizer='old', learningRate=.0001, entropy=.03)
            following = advance(lineage, policy, optimizer, {})
            self.assertEqual(lineage['policy'], 'old')
            self.assertEqual(following['policy'], policy)
            self.assertEqual(following['learningRate'], .0001)
            restored = Learner.load(policy, optimizer)
            batch = episodes(learner)
            self.assertEqual(learner.update(batch, entropy=.03), restored.update(batch, entropy=.03))
            for a, b in zip(learner.params, restored.params):
                np.testing.assert_array_equal(a, b)
            ci.require_rules(json.loads(policy.read_text()))

    def test_rejected_evaluations_leave_all_learners_and_optimizer_paths_untouched(self):
        class Runner:
            def evaluate(self, games, path, mode=None, scores_path=None):
                return dict.fromkeys(ci.STYLES + ['all', 'scripted'], .8 if path.name == 'coach.json' else .4)

        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)
            state = dict(champion='coach.json', learners={name: dict(policy=f'{name}.json', optimizer=f'{name}-opt.json')
                         for name in ['steady', 'balanced', 'exploring']})
            before = copy.deepcopy(state)
            teams = [[dict(speciesId=f'{i}-{j}') for j in range(3)] for i in range(12)]
            config = dict(seed=1, screenField=2, minimumGenerations=2)
            with patch('persistent_battle_training.paired_interval', return_value=dict(lower95=-.5, upper95=0)):
                result = checkpoint_population(run, Runner(), dict(heldOut=teams), config, state, 5, lambda _: None)
            self.assertFalse(result['accepted'])
            self.assertIsNone(result['nominated'])
            self.assertEqual(state, before)

    def test_entropy_setting_changes_learning_but_invalid_values_are_rejected(self):
        a, b = Learner(['a'], hidden=8), Learner(['a'], hidden=8)
        data = episodes(a)
        a.update(data, epochs=1, entropy=0)
        b.update(data, epochs=1, entropy=.2)
        self.assertTrue(any(not np.array_equal(x, y) for x, y in zip(a.params, b.params)))
        for value in [-1, float('nan'), float('inf')]:
            with self.assertRaisesRegex(ValueError, 'entropy coefficient'):
                Learner(['a']).update([], entropy=value)


if __name__ == '__main__':
    unittest.main()
