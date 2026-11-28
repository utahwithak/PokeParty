import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

from distill_switch import teaching_cases
from train_battler import ROOT, roster_key
from train_observable_switch import load_dataset


class ObservableSwitchDatasetTests(unittest.TestCase):
    def dataset(self, root):
        rows = [dict(x=[.1, .2], y=1, legal=[0, 1], rosters=[[f'{p}-a'], [f'{p}-b']], partition=p)
                for p in ['train', 'validation'] for _ in range(8)]
        path = root / 'switch_dataset.jsonl'
        path.write_text(''.join(json.dumps(r) + '\n' for r in rows))
        return path, rows

    def test_overlapping_rosters_and_illegal_or_nonfinite_inputs_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            path, rows = self.dataset(Path(folder))
            load_dataset(path, ['a', 'b'])
            for change in [lambda r: r[-1].update(rosters=r[0]['rosters']),
                           lambda r: r[0].update(y=2), lambda r: r[0].update(x=[float('nan'), 0]),
                           lambda r: r[0].update(partition='unknown')]:
                self.dataset(Path(folder))
                current = json.loads('[' + ','.join(path.read_text().splitlines()) + ']')
                change(current)
                path.write_text(''.join(json.dumps(r) + '\n' for r in current))
                with self.assertRaises(ValueError):
                    load_dataset(path, ['a', 'b'])

    def test_classifier_trains_with_explicit_roster_partitions(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            path, _ = self.dataset(root)
            (root / 'switch_meta.json').write_text(json.dumps(dict(featureNames=['a', 'b'])))
            output = root / 'model.json'
            subprocess.run([sys.executable, str(ROOT / 'rl/train_observable_switch.py'), str(path),
                            str(output), '--epochs', '4'], capture_output=True, check=True)
            model = json.loads(output.read_text())
            self.assertEqual(model['trainingPositions'], 8)
            self.assertEqual(model['validationPositions'], 8)
            self.assertTrue(np.isfinite(model['W1']).all())
            self.assertTrue(np.isfinite(model['validationLoss']))

    def test_fixture_rosters_cannot_enter_local_validation(self):
        teams = [[dict(speciesId=f'{i}-{j}') for j in range(3)] for i in range(12)]
        games = [dict(playerA='chain', playerB='spam', teamA=a, teamB=b, scoreA=a % 2, ratingA=(a % 2)*1000)
                 for a in range(12) for b in range(a+1, 12)]
        report = dict(teams=teams, players=['chain', 'chain2', 'spam'], games=games, energyBias=0)
        fixture = dict(teams=teams[:2], opponent='spam', seat=0, energyBias=0, baseline=dict(score=0, rating=0))
        cases = teaching_cases([report], [fixture], 6, 1, 42)
        self.assertEqual(cases, teaching_cases([report], [fixture], 6, 1, 42))
        partitions = {part: {roster_key(t) for c in cases if c['partition']==part for t in c['teams']}
                      for part in ['train', 'validation']}
        self.assertFalse(partitions['train'] & partitions['validation'])
        self.assertTrue({roster_key(t) for t in fixture['teams']} <= partitions['train'])
