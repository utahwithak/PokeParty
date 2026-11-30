import copy
import unittest
from audit_opponent_style import guarded_values

import numpy as np

from train_opponent_style import CLASSES, FEATURES, episode_weights, fit, metrics, state_features, validated_rows


def examples():
    rows = []
    for partition in ['train', 'validation']:
        for label, style in enumerate(CLASSES):
            for game in range(2):
                x = [0.] * len(FEATURES)
                x[label] = 1
                rows.append(dict(partition=partition, episode=f'{partition}:{style}:{game}', style=style,
                                 rosters=[f'{partition}-a', f'{partition}-b'], x=x, clock=1000, evidence=2))
    return rows


class OpponentStyleTrainingTests(unittest.TestCase):
    def test_reference_veto_rejects_clear_loss_and_retains_ties(self):
        adaptive = dict(v=[.5, .75, 1], c=0, legal=[0, 1])
        reference = dict(v=[.875, .5, 1], c=0, legal=[0, 1])
        self.assertEqual(guarded_values(adaptive, reference), reference['v'])
        reference['v'] = [.5, .5, 1]
        self.assertEqual(guarded_values(adaptive, reference), adaptive['v'])

    def test_reference_veto_checks_staying_and_existing_margin(self):
        adaptive = dict(v=[.75, .5], c=0, legal=[0, 1])
        reference = dict(v=[.5, .75], c=0, legal=[0, 1])
        self.assertEqual(guarded_values(adaptive, reference), reference['v'])
        adaptive['v'] = [.5, .75]
        reference['v'] = [.53125, .5]
        self.assertEqual(guarded_values(adaptive, reference), adaptive['v'])

    def test_games_receive_equal_weight_despite_prefix_count(self):
        weights = episode_weights([dict(episode='a')] * 3 + [dict(episode='b')])
        self.assertAlmostEqual(weights[:3].sum(), .5)
        self.assertAlmostEqual(weights[3], .5)

    def test_rejects_roster_leakage_across_partitions(self):
        rows = examples()
        rows[-1]['rosters'] = ['train-a']
        with self.assertRaisesRegex(ValueError, 'rosters overlap'):
            validated_rows(rows)

    def test_rejects_episode_leakage_even_when_rosters_are_disjoint(self):
        rows = examples()
        rows[-1]['episode'] = rows[0]['episode']
        with self.assertRaisesRegex(ValueError, 'episodes overlap'):
            validated_rows(rows)

    def test_public_projection_ignores_hidden_labels_and_resources(self):
        state = dict.fromkeys(['opponentCharges', 'ownCharges', 'resolvedOpponentCharges', 'comparedCharges',
            'opponentCost', 'opponentPower', 'expensiveCharges', 'chargeRunningMilliseconds', 'shieldsSpent',
            'shieldHP', 'shieldHPReadings', 'earlyShields', 'lateShields', 'fieldChanges', 'runningMilliseconds',
            'relativePower', 'relativeCost'], 0)
        self.assertEqual(state_features(state), [0.] * len(FEATURES))
        poisoned = dict(state, actualOpponentStyle='patient', trueOpponentEnergy=99, actualOpponentTeam=['forbidden'])
        self.assertEqual(state_features(state), state_features(poisoned))

    def test_rejects_invalid_public_features_and_missing_classes(self):
        rows = examples()
        rows[0]['x'][0] = float('nan')
        with self.assertRaisesRegex(ValueError, 'feature vector'):
            validated_rows(rows)
        with self.assertRaisesRegex(ValueError, 'four classes'):
            validated_rows([r for r in examples() if r['style'] != 'patient'])

    def test_opening_without_evidence_does_not_train_a_label_shortcut(self):
        rows = examples()
        opening = copy.deepcopy(rows[0])
        opening.update(evidence=0, style='forbidden', x=[999] * len(FEATURES))
        selected = validated_rows([opening] + rows)
        self.assertEqual(len(selected['train']), 8)

    def test_metric_uses_last_prefix_per_episode(self):
        rows = [dict(episode='a', style='balanced'), dict(episode='a', style='balanced')]
        p = np.array([[0, 0, 0, 1], [1, 0, 0, 0]], dtype=float)
        report = metrics(rows, p)
        self.assertEqual(report['finalEpisodeAccuracy'], 1)
        self.assertEqual(report['finalEpisodes'], 1)

    def test_learns_public_signal_and_exports_raw_feature_weights(self):
        rows = examples()
        model = fit(rows, epochs=150)
        self.assertTrue(model['classificationGatePassed'])
        self.assertEqual(model['classes'], CLASSES)
        self.assertEqual(model['featureNames'], FEATURES)
        self.assertFalse(set(model['trainingRosterKeys']) & set(model['validationRosterKeys']))
        for label in range(4):
            x = np.zeros(len(FEATURES)); x[label] = 1
            logits = np.array(model['weights']) @ x + model['bias']
            self.assertEqual(int(logits.argmax()), label)


if __name__ == '__main__':
    unittest.main()
