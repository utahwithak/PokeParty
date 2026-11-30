import unittest

from evaluate_sampled_agent import replay_command, summarize


class SampledAgentEvaluationTests(unittest.TestCase):
    def test_sampled_and_greedy_modes_relocate_frozen_dependencies(self):
        command = ['old-engine', 'old-data', '100', 'old-models', '--teams', 'old-teams', '--agent-policy', 'old-policy',
                   '--out', 'old-result', '--agent-seed', '1', '--agent-evaluate', '--agent-collect']
        sampled = replay_command(command, 'engine', 'inputs', 'teams', 'policy', 'result', 42, False)
        self.assertEqual(sampled[:4], ['engine', 'inputs', '100', 'inputs'])
        self.assertNotIn('--agent-evaluate', sampled)
        self.assertNotIn('--agent-collect', sampled)
        for flag, value in [('--teams', 'teams'), ('--agent-policy', 'policy'), ('--out', 'result'), ('--agent-seed', '42')]:
            self.assertEqual(sampled[sampled.index(flag) + 1], value)
        self.assertIn('--agent-evaluate', replay_command(command, 'engine', 'inputs', 'teams', 'policy', 'result', 42, True))
        self.assertEqual(command[7], 'old-policy')

    def test_paired_summary_preserves_fields_styles_and_replicates(self):
        rows = [dict(candidate=1, champion=0, field=1, style='patient', replicate=0),
                dict(candidate=0, champion=1, field=2, style='champion', replicate=0),
                dict(candidate=.5, champion=0, field=1, style='patient', replicate=1)]
        result = summarize(rows)
        self.assertAlmostEqual(result['difference'], 1 / 6)
        self.assertEqual(result['byStyle']['patient']['difference'], .75)
        self.assertEqual(result['byField']['2']['difference'], -1)
        self.assertEqual(result['byReplicate']['0']['difference'], 0)

    def test_invalid_or_missing_terminal_scores_are_rejected(self):
        with self.assertRaises(ValueError):
            summarize([])
        with self.assertRaises(ValueError):
            summarize([dict(candidate=float('nan'), champion=0)])


if __name__ == '__main__':
    unittest.main()
