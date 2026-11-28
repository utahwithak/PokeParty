import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

from search_training_loop import episode_rows, evaluation_summary, parity_dataset
from train_battler import ROOT
from train_search_switch import select
from evaluate_belief_search import STYLES, summarize, mirror_controls
from probe_belief_losses import choose_cases
from sweep_belief_search import pick_cases


class SearchLearningTests(unittest.TestCase):
    def test_development_sampling_keeps_complete_assignment_actor_blocks(self):
        rows = [dict(seed=seed, style='champion', pairing=pair, seat=seat, actor=actor)
                for seed in [1,2] for pair in range(6) for seat in [0,1] for actor in [0,1]]
        picked = pick_cases(rows, 2, 7)
        self.assertEqual(picked, pick_cases(rows, 2, 7))
        self.assertEqual(len(picked), 16)
        with self.assertRaisesRegex(ValueError, 'both assignments'):
            pick_cases(rows[1:], 6, 7)

    def test_counterfactual_selection_is_reproducible_and_outcome_stratified(self):
        rows = [dict(id=i, baseline=.5, search=(0 if i<5 else 1 if i<10 else .5)) for i in range(15)]
        chosen = choose_cases(rows, 8, 7)
        self.assertEqual(chosen, choose_cases(rows, 8, 7))
        self.assertEqual(len({r['id'] for r in chosen}), 8)
        self.assertEqual(sum(r['search'] < r['baseline'] for r in chosen), 4)
        self.assertEqual(sum(r['search'] > r['baseline'] for r in chosen), 4)

    def test_mirror_control_uses_actor_labels_in_identical_games(self):
        # Simulator seat effects can make team swapping non-antisymmetric.
        # Identical self-play with the score read from opposite actors must complement.
        rows = [dict(seed=1, pairing=0, seat=seat, style='champion', actor=actor, baseline=actor)
                for seat in [0, 1] for actor in [0, 1]]
        self.assertEqual(mirror_controls(rows), dict(checkedGames=4, passed=True))
        rows[1]['baseline'] = 0
        with self.assertRaisesRegex(ValueError, 'actor labels'):
            mirror_controls(rows)

    def test_mirror_control_rejects_a_missing_actor(self):
        rows = [dict(seed=1, pairing=0, seat=0, style='champion', actor=0, baseline=.5)]
        with self.assertRaisesRegex(ValueError, 'actor labels'):
            mirror_controls(rows)

    def test_search_checkpoint_cannot_hide_a_simulator_seat_regression(self):
        rows = [dict(seed=seed, style=style, actor=actor, baseline=.5, search=1 if actor==0 else .4)
                for seed in range(4) for style in STYLES for actor in [0, 1]]
        report = summarize(rows, [1], 4)
        self.assertGreater(report['difference'], 0)
        self.assertFalse(report['checks']['positiveInBothSimulatorSeats'])
        self.assertFalse(report['passed'])

    def test_search_checkpoint_requires_replication_styles_and_latency(self):
        rows = [dict(seed=seed, style=style, baseline=0, search=1)
                for seed in range(4) for style in STYLES]
        self.assertTrue(summarize(rows, [1, 2, 3], 4)['passed'])
        self.assertFalse(summarize(rows, [1000], 4)['passed'])
        for row in rows:
            if row['style'] == 'patient':
                row.update(baseline=1, search=0)
        report = summarize(rows, [1], 4)
        self.assertGreater(report['difference'], 0)
        self.assertFalse(report['checks']['positiveAgainstEachStyle'])
        self.assertFalse(report['passed'])

    def test_evaluation_preserves_field_differences_and_ties(self):
        rows = [dict(seed=1, baseline=0, search=1, student=.5),
                dict(seed=1, baseline=1, search=1, student=0),
                dict(seed=2, baseline=.5, search=0, student=1)]
        report = evaluation_summary(rows)
        self.assertEqual(report['pairedGames'], 3)
        self.assertAlmostEqual(report['searchMinusBaseline'], 1 / 6)
        self.assertEqual(report['fields'][0]['searchMinusBaseline'], .5)
        self.assertEqual(report['fields'][1]['searchMinusBaseline'], -.5)

    def test_conservative_selector_masks_illegal_and_requires_strict_gain(self):
        q = np.array([[0, .05, 99], [0, .051, 99]])
        legal = np.array([[1, 1, 0], [1, 1, 0]], dtype=bool)
        np.testing.assert_array_equal(select(q, legal, np.array([0, 0])), [0, 1])

    def test_equal_information_analytic_task_learns_on_unseen_inputs(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            dataset = parity_dataset(root / 'parity')
            model = root / 'model.json'
            subprocess.run([sys.executable, str(ROOT / 'rl/train_search_switch.py'), str(dataset), str(model)],
                           check=True, capture_output=True)
            report = json.loads(model.read_text())
            self.assertLess(report['validationRegret'], .25 * report['baselineRegret'])
            self.assertGreater(report['validationOverrides'], 0)
            self.assertEqual(report['modelKind'], 'belief-action-advantages-v1')

    def test_learner_rows_preserve_behavior_and_expected_outcome_targets(self):
        observation = dict(own=[], active=0, ownShields=1, opponentShields=1, opponent={}, history=[],
                           opponentOthers=2, mandatory=False, locked=False, clock=0, timing={})
        label = dict(observation=observation, x=[.1], legal=[0, 1], c=0, chosen=1, v=[.2, .8, 0], y=1)
        episode = dict(featureNames=['public'], labels=[label])
        case = dict(partition='train', teams=[[dict(speciesId='a')], [dict(speciesId='b')]])
        row = episode_rows(case, episode, 2)[0]
        self.assertEqual(row['iteration'], 2)
        self.assertEqual(row['chosen'], 1)
        self.assertEqual(row['v'], [.2, .8, 0])
        observation['actualOpponentTeam'] = ['forbidden']
        with self.assertRaisesRegex(ValueError, 'public observation boundary'):
            episode_rows(case, episode, 2)

    def test_invalid_sampled_probabilities_rejected(self):
        observation = dict(own=[], active=0, ownShields=1, opponentShields=1, opponent={}, history=[],
                           opponentOthers=2, mandatory=False, locked=False, clock=0, timing={})
        label = dict(observation=observation, x=[.1], legal=[0, 1], c=0, chosen=0, v=[.2, float('nan'), 0], y=1)
        with self.assertRaisesRegex(ValueError, 'sampled action values'):
            episode_rows(dict(partition='train', teams=[]), dict(featureNames=['public'], labels=[label]), 1)
