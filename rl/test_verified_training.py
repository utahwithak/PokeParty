import hashlib
from pathlib import Path
import tempfile
import unittest

from coach_iteration import RULES_VERSION
from start_verified_training import verify_frozen


class VerifiedTrainingTests(unittest.TestCase):
    def test_frozen_inputs_sources_and_generator_are_verified_before_training(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for folder in ['inputs', 'source', 'engine']:
                (root / folder).mkdir()
            paths = [root / 'inputs/data.json', root / 'source/trainer.py', root / 'engine/generate']
            for path in paths:
                path.write_bytes(b'original')
            digest = hashlib.sha256(b'original').hexdigest()
            job = dict(rulesVersion=RULES_VERSION, inputSHA256={'data.json': digest},
                       sourceSHA256={'trainer.py': digest}, generatorSHA256=digest)
            verify_frozen(root, job)
            for path in paths:
                path.write_bytes(b'changed')
                with self.subTest(path=path.name), self.assertRaisesRegex(ValueError, 'changed'):
                    verify_frozen(root, job)
                path.write_bytes(b'original')

    def test_old_rules_cannot_be_used_even_with_intact_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'engine').mkdir()
            (root / 'engine/generate').write_bytes(b'engine')
            job = dict(rulesVersion='legacy', inputSHA256={}, sourceSHA256={},
                       generatorSHA256=hashlib.sha256(b'engine').hexdigest())
            with self.assertRaisesRegex(ValueError, 'fresh run'):
                verify_frozen(root, job)


if __name__ == '__main__':
    unittest.main()
