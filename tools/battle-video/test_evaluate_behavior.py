import copy
import unittest

from evaluate_behavior import dataset, evaluate, features, fit, leave_one_battle_out


def example(identifier, battle):
    return dict(id=identifier, battleId=battle, input=dict(timestamp=10,
        visibleFactsReviewed=dict(ownActive='Shelgon', opponentActive='Persian',
            ownHealthBand='green', opponentHealthBand='red', availableOwnShields=2,
            shieldPromptVisible=True, incomingMoveKnown=False)))


class BehaviorEvaluationTests(unittest.TestCase):
    def test_each_battle_is_predicted_once_without_its_own_labels_in_fitting(self):
        inputs = [example(str(i), b) for i,b in enumerate(['a','a','b','c'])]
        labels = [dict(id=str(i), action=dict(type='shield', use=bool(i%2)), actionEvidenceAt=12) for i in range(4)]
        report = leave_one_battle_out(inputs, labels)
        self.assertEqual(report['decisions'],4)
        self.assertEqual(len({p['id'] for p in report['predictions']}),4)
        for fold in report['folds']:
            self.assertFalse(set(fold['trainingBattles']) & set(fold['evaluationBattles']))
        # Both class recalls are defined for the pooled out-of-battle predictions.
        self.assertIsNotNone(report['metrics']['majority']['balancedAccuracy'])

    def test_earlier_incoming_attack_frame_can_replace_already_selected_prompt(self):
        row = example('x','b')
        facts = row['input']['visibleFactsReviewed']
        facts['shieldPromptVisible'] = False
        facts['incomingAttackVisible'] = True
        self.assertEqual(features(row)[0],'Shelgon')
        facts['incomingAttackVisible'] = False
        with self.assertRaises(ValueError):
            features(row)

    def test_whole_battle_split_and_unseen_categories(self):
        inputs = [example(str(i), b) for i,b in enumerate(['a','a','b','b'])]
        labels = [dict(id=str(i), action=dict(type='shield', use=bool(i%2)), actionEvidenceAt=12) for i in range(4)]
        train, test = dataset(inputs, labels, {'b'})
        self.assertEqual({r['battleId'] for r in train}, {'a'})
        self.assertEqual({r['battleId'] for r in test}, {'b'})
        predictor = fit(train)['categorical_naive_bayes']
        self.assertIsInstance(predictor(('Unseen',)*5), bool)
        report = evaluate(train, test)
        self.assertEqual(report['evaluationDecisions'], 2)
        # Evaluation labels cannot change the fitted predictor.
        altered = copy.deepcopy(test)
        for r in altered:
            r['y'] = not r['y']
        self.assertEqual([p['predictions'] for p in report['predictions']],
                         [p['predictions'] for p in evaluate(train, altered)['predictions']])

    def test_feature_whitelist_ignores_future_evidence_and_metadata(self):
        row = example('x','b')
        before = features(row)
        row['battleId'] = 'future-outcome'
        row['input']['observedChargedAttacks'] = ['Future move']
        row['input']['visibleFactsReviewed']['futureExplanation'] = 'shield'
        self.assertEqual(before, features(row))
        row['input']['visibleFactsReviewed']['availableOwnShields'] = 0
        with self.assertRaises(ValueError):
            features(row)

    def test_rejects_misalignment_and_post_action_inputs(self):
        inputs = [example('x','a'),example('y','b')]
        labels = [dict(id=r['id'],action=dict(type='shield',use=True),actionEvidenceAt=12) for r in inputs]
        with self.assertRaises(ValueError):
            dataset(inputs,labels,{'missing'})
        labels[0]['actionEvidenceAt'] = 9
        with self.assertRaises(ValueError):
            dataset(inputs,labels,{'b'})


if __name__ == '__main__':
    unittest.main()
