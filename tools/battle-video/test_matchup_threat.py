import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from evaluate_matchup_threat import (Catalog, MODELS, MATCHUP, THREAT,
                                     public_features, recording_folds, success)


ROOT = Path(__file__).resolve().parents[2]


class MatchupThreatTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.catalog = Catalog(json.loads((ROOT/'PokeParty/Resources/seed_gamemaster.json').read_text()),
                              (ROOT/'Core/Sources/BattleCore/TypeChart.swift').read_text())

    def state(self):
        row = dict(id='x', battleId='battle', input=dict(timestamp=10,
            visibleFactsReviewed=dict(ownActive='Mimikyu', opponentActive='Hydreigon'),
            frameHistory=[dict(timestamp=1, path='earlier')], observedChargedAttacks=[]))
        frames = {'earlier': dict(timestamp=1, path='earlier', lines=[])}
        return row, frames

    def test_project_type_interactions_and_ambiguous_forms(self):
        self.assertAlmostEqual(self.catalog.effectiveness('fairy', ('dark', 'dragon')), 2.56, places=6)
        self.assertAlmostEqual(self.catalog.effectiveness('dragon', ('ghost', 'fairy')), .390625)
        self.assertIsNone(self.catalog.resolve('Ninetales'))
        self.assertEqual(self.catalog.resolve('Ninetales', 'ninetales_alolan')['types'], ('fairy', 'ice'))
        with self.assertRaisesRegex(ValueError, 'visible species'):
            self.catalog.resolve('Ninetales', 'marowak')

    def test_possible_threat_is_not_actual_move_and_future_reveals_are_excluded(self):
        row, frames = self.state()
        before, _ = public_features(row, self.catalog, frames, [.05, .10], {})
        self.assertEqual(before['possibleMaxChargedPower'], 'very-high')
        self.assertEqual(before['previouslyRevealedChargedPower'], 'unknown')
        for t in (10, 11):
            row['input']['observedChargedAttacks'].append(dict(firstSeen=t, actor='Hydreigon', move='Flash Cannon'))
        frames['future'] = dict(timestamp=12, path='future', lines=[])
        after, _ = public_features(row, self.catalog, frames, [.05, .10], {})
        self.assertEqual(before, after)
        row['input']['observedChargedAttacks'].append(dict(firstSeen=5, actor='Hydreigon', move='Brutal Swing'))
        revealed, _ = public_features(row, self.catalog, frames, [.05, .10], {})
        self.assertNotEqual(revealed['previouslyRevealedChargedPower'], 'unknown')

    def test_revealed_actor_is_ambiguous_after_own_side_shows_species(self):
        row, frames = self.state()
        row['input']['observedChargedAttacks'] = [dict(firstSeen=5, actor='Hydreigon', move='Brutal Swing')]
        frames['earlier']['lines'] = [dict(text='Hydreigon', confidence=1, box=[.01, .06, .2, .02])]
        values, _ = public_features(row, self.catalog, frames, [.05, .10], {})
        self.assertEqual(values['previouslyRevealedChargedPower'], 'unknown')

    def test_form_evidence_rejects_future_other_battle_and_changed_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'frame';path.write_bytes(b'original frame')
            row, _ = self.state();row['input']['visibleFactsReviewed']['opponentActive'] = 'Ninetales'
            row['input']['frameHistory'] = [dict(timestamp=1, path=str(path))]
            frames = {str(path):dict(timestamp=1, path=str(path), lines=[])}
            review = dict(speciesId='ninetales_alolan', observedAt=1, frame=str(path),
                          frameSHA256=hashlib.sha256(path.read_bytes()).hexdigest())
            values, _ = public_features(row, self.catalog, frames, [.05, .10], {('x','opponent'):review})
            self.assertNotEqual(values[MATCHUP[0]], 'unknown')
            for bad in (dict(review, observedAt=10), dict(review, frame='other-battle')):
                with self.assertRaisesRegex(ValueError, 'earlier same-battle'):
                    public_features(row, self.catalog, frames, [.05, .10], {('x','opponent'):bad})
            path.write_bytes(b'changed')
            with self.assertRaisesRegex(ValueError, 'unchanged'):
                public_features(row, self.catalog, frames, [.05, .10], {('x','opponent'):review})

    def test_whole_recording_holdout_and_test_labels_do_not_fit(self):
        names = MODELS['plus_matchup_and_threat']
        groups = {source:[dict(id=f'{source}/{i}', battleId=f'{source}/b', y=bool(i%2),
                              values={name:str(i%2) for name in names}) for i in range(4)]
                  for source in ('one', 'two', 'three', 'four')}
        folds, before = recording_folds(groups)
        for fold in folds:
            self.assertNotIn(fold['heldOutRecording'], fold['trainingRecordings'])
            self.assertEqual(fold['trainingDecisions'], 12)
        changed = copy.deepcopy(groups)
        for row in changed['four']:
            row['y'] = not row['y']
        _, after = recording_folds(changed)
        self.assertEqual([p['predictions'] for p in before if p['id'].startswith('four/')],
                         [p['predictions'] for p in after if p['id'].startswith('four/')])

    def test_success_gate_rejects_average_gain_that_hides_recording_regression(self):
        folds = [dict(metrics={'plus_matchup_and_threat':dict(balancedAccuracy=v),
                              'resource_context':dict(balancedAccuracy=.6),
                              'training_majority':dict(balancedAccuracy=.5)})
                 for v in (.9, .9, .9, .4)]
        result = success(folds, dict(macroBalancedAccuracyGainOverResourceAtLeast=.05,
            beatsMajorityBalancedAccuracyOnAtLeastRecordings=3,
            maxPerRecordingBalancedAccuracyRegressionVersusResource=.05))
        self.assertFalse(result['passed'])


if __name__ == '__main__':
    unittest.main()
