import unittest

from diagnose import diagnose, margin, name_key, timeline

MOVES = {'PSYSTRIKE': dict(energy=45), 'SHADOW_BALL': dict(energy=55)}
OPPONENTS = [dict(speciesId='mewtwo', speciesName='Mewtwo', chargedMoveIds=['PSYSTRIKE', 'SHADOW_BALL'])]


def frame(t, source='observation', outcome=None, **state):
    base = dict(myName='Ho-Oh', opponent='Mewtwo', myShields=2, opponentShields=2, myAlive=3, opponentAlive=3,
                myHP=.9, opponentHP=.9, opponentEnergy=20)
    base.update(state)
    f = dict(t=t, source=source, state=base)
    if outcome:
        f['outcome'] = outcome
    return f


def session(frames, calls=(), endgame=(), outcome='loss'):
    return dict(name='test', frames=frames, observations=[f for f in frames if f['source'] == 'observation'],
                trace=dict(calls=list(calls), endgame=list(endgame), hpEstimates=[]), traceSource='shadow.json',
                team=[], opponents=OPPONENTS, outcome=outcome)


class DiagnoseTests(unittest.TestCase):
    def test_lookalike_names_compare_equal(self):
        self.assertEqual(name_key('Hо-Оh'), name_key('Ho-Oh'))
        self.assertEqual(name_key('Shellos41'), name_key('Shellos'))

    def test_timeline_ignores_unread_values(self):
        events = timeline([frame(0)['state'] and frame(0), frame(1, myShields=None), frame(2, myShields=1)])
        self.assertEqual([(e['what'], e['before'], e['after']) for e in events], [('myShields', 2, 1)])

    def test_rule_breaking_reads_are_flagged_near_the_loss(self):
        frames = [frame(0), frame(1, myShields=1), frame(2, myShields=2), frame(3, myHP=.2), frame(4, myHP=.7),
                  frame(5, outcome='loss')]
        result = diagnose(session(frames), MOVES)
        kinds = {f['kind'] for f in result['flags']}
        self.assertEqual(kinds, {'count-rose', 'hp-rose'})
        self.assertTrue(all(f['nearDecisive'] for f in result['flags']))
        self.assertTrue(any(c.startswith('perception') for c in result['causes']))

    def test_call_on_a_wrong_hp_belief(self):
        frames = [frame(0, myHP=.7), frame(1, myHP=.17), frame(2, myHP=.17), frame(3, myHP=.7), frame(9, outcome='loss', myHP=.7)]
        calls = [dict(t=1.5, kind='charge', intended='throw Brave Bird'), dict(t=5, kind='charge', intended='hold')]
        result = diagnose(session(frames, calls), MOVES)
        self.assertEqual([c['onWrongHP'] for c in result['calls']], [True, False])

    def test_throw_at_a_believed_unaffordable_energy(self):
        frames = [frame(0, opponentEnergy=30), frame(10, opponentEnergy=50)]
        calls = [dict(t=0.1, kind='shield', intended='shield'), dict(t=10.1, kind='shield', intended='shield')]
        result = diagnose(session(frames, calls, outcome='win'), MOVES)
        self.assertEqual([c['short'] for c in result['energyChecks']], [True, False])

    def test_unexecuted_call_and_close_rollout(self):
        calls = [dict(t=1, kind='switch', intended='switch to Palkia', decider='rollout', agrees=False, human='stayed',
                      options=[dict(label='stay', score=.40), dict(label='Palkia', score=.42)])]
        result = diagnose(session([frame(0), frame(5, outcome='loss')], calls), MOVES)
        self.assertTrue(result['calls'][0]['notExecuted'])
        self.assertTrue(result['calls'][0]['close'])

    def test_shield_rollout_margin_is_per_move(self):
        call = dict(kind='shield', decider='rollout', options=[
            dict(label='Shadow Ball shield', score=.5), dict(label='Shadow Ball tank', score=.3),
            dict(label='Psystrike shield', score=.4), dict(label='Psystrike tank', score=.39)])
        self.assertAlmostEqual(margin(call), .2)

    def test_endgame_turning_point_resets_when_winnable_again(self):
        endgame = [dict(t=10, winnable=False), dict(t=20, winnable=True), dict(t=30, winnable=False)]
        result = diagnose(session([frame(0), frame(40, outcome='loss')], endgame=endgame), MOVES)
        self.assertEqual(result['noWinConFrom'], 30)


if __name__ == '__main__':
    unittest.main()
