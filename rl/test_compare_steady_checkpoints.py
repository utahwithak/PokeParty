import json
from pathlib import Path
import tempfile
import unittest

from coach_validation import roster_key
from compare_steady_checkpoints import embedded_teams, evaluate, unused_teams


class CheckpointComparisonTests(unittest.TestCase):
    def test_external_rosters_exclude_known_triples_even_with_order_and_shadow_variants(self):
        members = [dict(speciesId=f'mon-{i}', fastMoveId='fast', chargedMoveIds=['charge']) for i in range(30)]
        known = [members[i:i+3] for i in range(0, 30, 3)]
        external = unused_teams(known, 100, 1)
        keys = {roster_key(t) for t in external}
        self.assertEqual(len(keys), 100)
        self.assertFalse(keys & {roster_key(t) for t in known})
        self.assertTrue(all(len(set(key)) == 3 for key in keys))
        self.assertEqual(external, unused_teams(known, 100, 1))

    def test_nested_team_inputs_contribute_exclusions(self):
        team = [dict(speciesId=str(i), fastMoveId='fast') for i in range(3)]
        self.assertEqual(list(embedded_teams(dict(population=[dict(team=team)]))), [team])
        self.assertFalse(list(embedded_teams(dict(pokemon=[dict(speciesId=str(i)) for i in range(3)]))))

    def test_scores_cannot_be_reused_for_changed_fields_or_policies(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            policy, scores = root / 'policy.json', root / 'scores.json'
            policy.write_text('{}')
            scores.write_text(json.dumps(dict(request=dict(policySHA256='wrong', gamesSHA256='wrong', mode='sample'))))
            with self.assertRaisesRegex(ValueError, 'context differs'):
                evaluate(root, None, [dict(seed=1)], policy, scores, 'test')


if __name__ == '__main__':
    unittest.main()
