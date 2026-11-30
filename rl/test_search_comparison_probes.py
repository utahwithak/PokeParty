import copy
import json
from pathlib import Path
import tempfile
import unittest

from probe_search_comparison import comparison_source, first_difference, relocate_command, select_cases


def label(index, chosen=0):
    return dict(index=index, chosen=chosen, c=0, x=[index], legal=[0, 1], observation=dict(clock=1000 * index))


class SearchComparisonProbeTests(unittest.TestCase):
    def test_replay_redirects_models_and_all_writable_paths(self):
        command = ['old-engine', 'old-input', '50', 'old-models', '--teams', 'old-teams',
                   '--out', 'archived.json', '--belief-style-trace', 'archived-style.json',
                   '--belief-style-model', 'old-style.json']
        changed = relocate_command(command, Path('/new/engine'), Path('/new/inputs'), Path('/new/case'),
                                   'candidate', Path('/new/style.json'))
        self.assertEqual(changed[:4], ['/new/engine', '/new/inputs', '50', '/new/inputs'])
        for flag, expected in [('--teams', '/new/case/teams.json'), ('--out', '/new/case/candidate.json'),
                               ('--belief-style-trace', '/new/case/candidate-style.json'),
                               ('--belief-style-model', '/new/style.json')]:
            self.assertEqual(changed[changed.index(flag) + 1], expected)
        self.assertEqual(command[7], 'archived.json')
        with self.assertRaisesRegex(ValueError, 'frozen style model'):
            relocate_command(command, Path('/new/engine'), Path('/new/inputs'), Path('/new/case'), 'candidate')

    def test_confirmation_normalization_preserves_reference_and_case_path(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory)
            config = dict(reference_search=True, max_changes=10000, margin_bps=500, prior='ranked', continuation='adaptive')
            (source / 'evaluation.json').write_text(json.dumps(dict(configuration=config)))
            row = dict(seed=9, pairing=3, seat=1, actor=0, style='champion', baseline=1, search=0, anchor=.5)
            (source / 'paired-outcomes.json').write_text(json.dumps([row]))
            _, _, variant, rows, paths, name = comparison_source(source, 'search')
            self.assertEqual(variant['continuation'], 'adaptive')
            self.assertEqual((rows[0]['reference'], rows[0]['search'], name), (1, 0, 'baseline'))
            self.assertEqual(paths, [source / 'field-9/003-1-champion-actor0'])
            with self.assertRaisesRegex(ValueError, 'unrestricted'):
                comparison_source(source, 'other')

    def test_first_difference_ignores_belief_memory_but_keeps_public_state(self):
        reference = dict(labels=[label(0), label(1)])
        candidate = copy.deepcopy(reference)
        candidate['labels'][0]['observation']['trackerMemory'] = dict(public=True)
        candidate['labels'][1]['chosen'] = 1
        original, changed = first_difference(reference, candidate)
        self.assertEqual((original['index'], changed['chosen']), (1, 1))
        self.assertIn('trackerMemory', candidate['labels'][0]['observation'])

    def test_rejects_state_divergence_before_actions(self):
        reference = dict(labels=[label(0)])
        candidate = dict(labels=[label(0, 1)])
        candidate['labels'][0]['observation']['clock'] = 500
        with self.assertRaisesRegex(ValueError, 'public state'):
            first_difference(reference, candidate)

    def test_rejects_illegal_differences_and_missing_changes(self):
        reference = dict(labels=[label(0)])
        candidate = dict(labels=[label(0, 1)])
        candidate['labels'][0]['legal'] = [1]
        with self.assertRaisesRegex(ValueError, 'legal'):
            first_difference(reference, candidate)
        with self.assertRaisesRegex(ValueError, 'without'):
            first_difference(reference, reference)

    def test_rejects_changed_fixed_reference_projection(self):
        reference = dict(labels=[label(0)])
        candidate = dict(labels=[label(0, 1)])
        candidate['labels'][0]['c'] = 1
        with self.assertRaisesRegex(ValueError, 'projection'):
            first_difference(reference, candidate)

    def test_selection_uses_distinct_regression_pairings_only(self):
        rows = [dict(seed=1, pairing=p, actor=a, style=style, reference=1, candidate=score)
                for p in range(5) for a in [0, 1] for style in ['patient', 'balanced'] for score in [0, 1]]
        selected = select_cases(rows, 'candidate', 'patient', 3, 7)
        self.assertEqual(selected, select_cases(rows, 'candidate', 'patient', 3, 7))
        self.assertEqual(len(selected), 3)
        self.assertEqual(len({(r['seed'], r['pairing']) for r in selected}), 3)
        self.assertTrue(all(r['style'] == 'patient' and r['candidate'] < r['reference'] for r in selected))


if __name__ == '__main__':
    unittest.main()
