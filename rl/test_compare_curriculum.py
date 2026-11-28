import copy
import unittest

from compare_curriculum import broad_dataset, compare_reports


def report():
    games = []
    for a, b in [('chain', 'chain2'), ('chain', 'spam'), ('chain2', 'spam')]:
        for seat in range(2):
            for ta, tb in [(0, 1), (1, 0)]:
                games.append(dict(playerA=a if seat == 0 else b, playerB=b if seat == 0 else a,
                                  teamA=ta, teamB=tb, scoreA=1, ratingA=900))
    return dict(seed=7, energyBias=10, teams=[[dict(speciesId='a')], [dict(speciesId='b')]],
                players=['chain', 'chain2', 'spam'], games=games)


class CurriculumComparisonTests(unittest.TestCase):
    def test_broad_order_preserved_and_only_exact_suffix_removed(self):
        self.assertEqual(broad_dataset(b'a\nb\nrepair\n', b'repair\n'), b'a\nb\n')
        for combined, repairs in [(b'a\nb\n', b'a\n'), (b'x\n', b'x\n'), (b'a\nb\n', b'')]:
            with self.assertRaises(ValueError):
                broad_dataset(combined, repairs)

    def test_paired_score_uses_candidate_seat(self):
        mixed, control = report(), report()
        next(g for g in mixed['games'] if g['playerB'] == 'chain2' and g['playerA'] == 'spam')['scoreA'] = 0
        result = compare_reports(mixed, control)
        self.assertEqual(result['meanMixedMinusBroad'], 0.25)
        self.assertEqual(result['field']['spam']['improvedGames'], 1)

    def test_team_order_and_baseline_drift_fail(self):
        original = report()
        for change in ('teams', 'baseline', 'missing', 'duplicate'):
            modified = copy.deepcopy(original)
            if change == 'teams':
                modified['teams'].reverse()
            elif change == 'baseline':
                next(g for g in modified['games'] if g['playerA'] == 'chain' and g['playerB'] == 'spam')['ratingA'] = 800
            elif change == 'missing':
                modified['games'].pop()
            else:
                modified['games'][-1] = modified['games'][-2].copy()
            with self.assertRaises(ValueError):
                compare_reports(original, modified)
