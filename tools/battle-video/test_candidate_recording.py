import unittest

from evaluate_candidate_recording import validate_candidate


class CandidateRecordingTests(unittest.TestCase):
    def setUp(self):
        self.protocol = {
            'candidate': {'id': 'new-video'},
            'recordingExclusions': [
                {'id': 'development-video', 'sourceSHA256': 'development-bytes'},
                {'id': 'previous-test', 'sourceSHA256': 'previous-test-bytes'},
            ],
        }

    def test_accepts_preselected_new_source(self):
        validate_candidate(self.protocol, {
            'sourceVideoId': 'new-video', 'sourceSHA256': 'new-bytes',
        })

    def test_rejects_unselected_source(self):
        with self.assertRaisesRegex(ValueError, 'preselected'):
            validate_candidate(self.protocol, {
                'sourceVideoId': 'different-video', 'sourceSHA256': 'new-bytes',
            })

    def test_rejects_previous_test_bytes_under_new_id(self):
        with self.assertRaisesRegex(ValueError, 'already used'):
            validate_candidate(self.protocol, {
                'sourceVideoId': 'new-video', 'sourceSHA256': 'previous-test-bytes',
            })

    def test_rejects_excluded_id_even_with_different_bytes(self):
        self.protocol['candidate']['id'] = 'previous-test'
        with self.assertRaisesRegex(ValueError, 'already used'):
            validate_candidate(self.protocol, {
                'sourceVideoId': 'previous-test', 'sourceSHA256': 'reencoded-bytes',
            })


if __name__ == '__main__':
    unittest.main()
