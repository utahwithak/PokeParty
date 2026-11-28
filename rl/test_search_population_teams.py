import copy
import itertools
import random
import unittest

from search_population_teams import candidate_scores, compare_players, mutate_team, revisit_teams, select_teams, team_key
from train_battler import roster_key


def member(name):
    return dict(speciesId=name, fastMoveId='F', chargedMoveIds=['C', 'D'], shadow=name.endswith('_shadow'))


def report():
    teams = [[member(n) for n in names] for names in [('a', 'b', 'c'), ('d', 'e', 'f'), ('g', 'h', 'i')]]
    games = []
    for a, b in itertools.permutations(range(3), 2):
        for pa, pb in [('chain', 'chain2'), ('chain2', 'chain')]:
            # chain always wins, so any seat inversion error changes the scores.
            games.append(dict(playerA=pa, playerB=pb, teamA=a, teamB=b,
                              scoreA=1 if pa == 'chain' else 0, ratingA=800 if pa == 'chain' else 200))
    return dict(players=['chain', 'chain2'], teams=teams, games=games)


class TeamSearchScoringTests(unittest.TestCase):
    def test_only_candidate_pilot_vs_anchors_counts_both_seats(self):
        scores = candidate_scores(report(), 1)
        self.assertEqual(len(scores), 2)
        self.assertTrue(all(row['score'] == 1 and row['rating'] == 800 for row in scores))

    def test_incomplete_duplicate_and_bad_scores_fail(self):
        for fault in ('missing', 'duplicate', 'score', 'seat'):
            data = report()
            if fault == 'missing':
                data['games'].pop()
            elif fault == 'duplicate':
                data['games'][-1] = data['games'][-2].copy()
            elif fault == 'score':
                data['games'][0]['scoreA'] = 0.25
            else:
                data['games'][0]['playerB'] = 'chain'
            with self.assertRaises(ValueError):
                candidate_scores(data, 1)

    def test_selected_teams_preserve_broad_champion_and_specialists(self):
        teams = [[member(n) for n in names] for names in [('a', 'b', 'c'), ('d', 'e', 'f'), ('g', 'h', 'i')]]
        rows = [dict(team=t, meanScore=mean, worstOpponentScore=min(x, y), meanRating=700,
                     opponents=dict(old=dict(score=x), new=dict(score=y)))
                for t, mean, x, y in zip(teams, [.8, .65, .7], [.8, 1, .5], [.8, .3, .9])]
        duplicate = copy.deepcopy(rows[0])
        duplicate['team'].reverse()
        selected = select_teams([*rows, duplicate], 3)
        self.assertEqual({roster_key(r['team']) for r in selected}, {roster_key(t) for t in teams})
        self.assertEqual(selected[0]['meanScore'], .8)

    def test_mutations_are_seeded_legal_and_do_not_modify_parents(self):
        team = [member(n) for n in ('a', 'b', 'c')]
        original = copy.deepcopy(team)
        catalog = [member(n) for n in ('a', 'a_shadow', 'b', 'c', 'd')]
        species = {m['speciesId']: dict(fastMoves=['F', 'G'], chargedMoves=['C', 'D', 'E']) for m in catalog}
        first, second = random.Random(77), random.Random(77)
        operations = set()
        for _ in range(100):
            result, operation = mutate_team(team, catalog, species, {'F', 'G', 'C', 'D', 'E'}, first)
            self.assertEqual((result, operation), mutate_team(team, catalog, species, {'F', 'G', 'C', 'D', 'E'}, second))
            operations.add(operation)
            self.assertEqual(len(set(roster_key(result))), 3)
            for m in result:
                self.assertEqual(len(set(m['chargedMoveIds'])), 2)
                self.assertIn(m['fastMoveId'], species[m['speciesId']]['fastMoves'])
                self.assertTrue(set(m['chargedMoveIds']) <= set(species[m['speciesId']]['chargedMoves']))
        self.assertEqual(team, original)
        self.assertEqual(operations, {'species', 'fast', 'charged', 'order'})

    def test_revisit_rotation_preserves_weak_rosters_and_cursor(self):
        teams = [[member(n) for n in names] for names in [('a', 'b', 'c'), ('d', 'e', 'f'), ('g', 'h', 'i')]]
        bank = [{'team': t, 'evaluations': {'old-player': {'meanScore': score}}}
                for t, score in zip(teams, [1, 0, .5])]
        original = copy.deepcopy(bank)
        first, cursor = revisit_teams(bank, [teams[0]], 1, 0)
        self.assertEqual(first, [teams[1]])
        second, cursor = revisit_teams(bank, [teams[0]], 1, cursor)
        self.assertEqual(second, [teams[2]])
        self.assertEqual(bank, original)

    def test_roster_identity_ignores_lead_and_shadow_but_variant_identity_keeps_them(self):
        team = [member(n) for n in ('a', 'b', 'c')]
        variant = list(reversed(copy.deepcopy(team)))
        variant[-1] = member('a_shadow')
        self.assertEqual(roster_key(team), roster_key(variant))
        self.assertNotEqual(team_key(team), team_key(variant))

    def test_player_comparison_requires_same_anchors_opponents_and_engine(self):
        team = [member(n) for n in ('a', 'b', 'c')]
        old_context = dict(pilot='old', pilotChainSHA256=['old'], anchorsSHA256='fixed',
                           opponentChainsSHA256={'opponent': ['fixed']}, generatorSHA256='engine')
        current_context = dict(old_context, pilot='new', pilotChainSHA256=['new'])
        old = dict(team=team, meanScore=.25)
        current = dict(team=team, meanScore=.75)
        bank = dict(contexts={'old': old_context}, teams=[dict(team=team, evaluations={'old': old})])
        self.assertEqual(compare_players(bank, current_context, {team_key(team): current})[0]['delta'], .5)
        for key in ('anchorsSHA256', 'opponentChainsSHA256', 'generatorSHA256'):
            changed = dict(current_context, **{key: 'changed'})
            self.assertEqual(compare_players(bank, changed, {team_key(team): current}), [])

    def test_renaming_the_same_player_is_not_an_improvement_comparison(self):
        context = dict(pilot='old', pilotChainSHA256=['same'], anchorsSHA256='same')
        bank = dict(contexts={'old': context}, teams=[])
        self.assertEqual(compare_players(bank, dict(context, pilot='renamed'), {}), [])
