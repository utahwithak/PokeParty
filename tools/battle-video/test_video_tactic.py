import copy
import itertools
import unittest

from evaluate_video_tactic import summarize


class VideoTacticTests(unittest.TestCase):
    def packet(self):
        protocol = dict(seed=1, ownHP=[.15, .25], ownEnergy=[45], opponentHP=[.4],
                        opponentEnergy=[0, 40], styles=['balanced', 'patient'], rosterPairs=2,
                        primaryAlternative=1,
                        success=dict(meanPairedScoreGainAtLeast=.05, worstHPOrEnergyOrStyleStratumGainAtLeast=-.05))
        rows = [dict(ownHP=hp, ownEnergy=e, opponentHP=ohp, opponentEnergy=oe, style=style,
                     roster=r, coachAction=2, scores=[0, 1, 0])
                for hp, e, ohp, oe, style, r in itertools.product(
                    protocol['ownHP'], protocol['ownEnergy'], protocol['opponentHP'],
                    protocol['opponentEnergy'], protocol['styles'], range(protocol['rosterPairs']))]
        return dict(rules='gbl-2026-turns-v2', protocolConfig=copy.deepcopy(protocol), controlChecks=2, rows=rows), protocol

    def test_paired_comparison_uses_each_coach_action(self):
        packet, protocol = self.packet()
        packet['rows'][0]['coachAction'] = 1
        result = summarize(packet, protocol)
        self.assertTrue(result['success'])
        self.assertEqual(result['meanPairedGain'], 15/16)
        self.assertEqual(result['tiedWorlds'], 1)

    def test_incomplete_duplicate_and_wrong_protocol_rejected(self):
        for mode in ['missing', 'duplicate', 'protocol', 'rules', 'control']:
            packet, protocol = self.packet()
            if mode == 'missing':
                packet['rows'].pop()
            elif mode == 'duplicate':
                packet['rows'][-1] = packet['rows'][0]
            elif mode == 'protocol':
                packet['protocolConfig']['seed'] = 2
            elif mode == 'rules':
                packet['rules'] = 'old'
            else:
                packet['controlChecks'] = 1
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                summarize(packet, protocol)

    def test_good_average_cannot_hide_bad_style(self):
        packet, protocol = self.packet()
        for row in packet['rows']:
            row['scores'] = [0, 1, 0] if row['style'] == 'balanced' else [0, 0, .5]
        result = summarize(packet, protocol)
        self.assertEqual(result['meanPairedGain'], .25)
        self.assertFalse(result['success'])

    def test_invalid_terminal_outcomes_rejected(self):
        packet, protocol = self.packet()
        packet['rows'][0]['scores'][0] = float('nan')
        with self.assertRaises(ValueError):
            summarize(packet, protocol)


if __name__ == '__main__':
    unittest.main()
