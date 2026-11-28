import json
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

import numpy as np

from train_battler import ROOT


class TeamContextTrainingTests(unittest.TestCase):
    def test_masked_control_cannot_use_bench_inputs_at_inference(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            names = [f'legacy-{i}' for i in range(39)] + ['own_bench_known'] + [f'bench-{i}' for i in range(14)]
            (root / 'throw_meta.json').write_text(json.dumps(dict(featureNames=names)))
            train = next(str(i) for i in range(100) if zlib.crc32(str(i).encode()) % 10 != 0)
            validation = next(str(i) for i in range(100) if zlib.crc32(str(i).encode()) % 10 == 0)
            rows = [dict(g=group, x=[.1] * 54, legal=[0, 1, 2], v=[0, 1000, 0], c=1)
                    for group in [train, validation] for _ in range(8)]
            dataset = root / 'data.jsonl'
            dataset.write_text(''.join(json.dumps(r) + '\n' for r in rows))
            output = root / 'masked.json'
            subprocess.run([sys.executable, str(ROOT / 'rl/train_throw.py'), str(dataset), str(output),
                            '--selection-margin', '40', '--mask-team-context'], check=True, capture_output=True)
            model = json.loads(output.read_text())
            self.assertTrue(model['maskedTeamContext'])
            self.assertEqual(model['featureNames'], names)
            weights = np.array(model['W1'])
            np.testing.assert_array_equal(weights[39:], np.zeros((15, 64)))
            first = np.ones(54)
            changed = first.copy()
            changed[39:] = 100
            np.testing.assert_array_equal(first @ weights, changed @ weights)
