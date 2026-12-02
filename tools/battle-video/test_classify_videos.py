import json
from pathlib import Path
import tempfile
import unittest

from classify_videos import classify, metadata_assessment


class VideoClassificationTests(unittest.TestCase):
    def test_channel_suffix_and_top_teams_are_not_proof_of_battles(self):
        assessment = metadata_assessment(dict(title='TOP TEAMS FOR LAIC CUP!! | Pokémon GO Battle League', duration=1287))
        self.assertEqual(assessment['category'], 'review')
        self.assertIn('special_cup', assessment['formatHints'])
        self.assertFalse(assessment['trainingEligible'])
        self.assertEqual(metadata_assessment(dict(title='A conversation | Pokémon GO PvP Battles'))['category'], 'review')

    def test_explicit_discussions_and_mixed_titles(self):
        titles = ['FULL DEEP DIVE on the NEW SEASONS GO Battle League Meta! | Pokémon GO PvP',
                  'I Ranked EVERY Pokémon In The NEW GBL Season',
                  "Here's EVERYTHING You Need To Know About The New PvP Season"]
        for title in titles:
            with self.subTest(title=title):
                self.assertEqual(metadata_assessment(dict(title=title))['category'], 'discussion_candidate')
        self.assertEqual(metadata_assessment(dict(title='Patch notes and my best battles'))['category'], 'review')

    def test_showcases_stay_provisional_and_formats_stay_separate(self):
        assessment = metadata_assessment(dict(title='MEGA GYARADOS SWEEPS GREAT LEAGUE!', duration=900))
        self.assertEqual(assessment['category'], 'battle_candidate')
        self.assertEqual(set(assessment['formatHints']), {'mega', 'great_league'})
        self.assertFalse(assessment['formatVerified'])
        self.assertFalse(assessment['battleFootageDetected'])
        self.assertEqual(metadata_assessment(dict(title='My best battles', duration=45))['category'], 'review')

    def test_frame_screening_promotes_presence_but_not_labels_and_absence_is_inconclusive(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            manifest = dict(status='complete', start=60, duration=10, sourceMetadata=dict(id='a'),
                            ocr=dict(status='complete', backend='rapidocr'))
            (path/'manifest.json').write_text(json.dumps(manifest))
            def write_frames(times, text='Attack incoming!'):
                (path/'ocr.jsonl').write_text(''.join(json.dumps(dict(timestamp=t, path=f'{t}.jpg',
                    lines=[dict(text=text, confidence=.95)]))+'\n' for t in times))
            videos = [dict(id='a', title='New season meta analysis')]
            write_frames([60, 60])
            result = classify(videos, [path])['videos'][0]['assessment']
            self.assertFalse(result['battleFootageDetected'])
            write_frames([60, 63])
            result = classify(videos, [path])['videos'][0]['assessment']
            self.assertEqual(result['category'], 'mixed_content')
            self.assertTrue(result['battleFootageDetected'])
            self.assertFalse(result['trainingEligible'])
            write_frames([60, 63], 'Team rankings')
            result = classify(videos, [path])['videos'][0]['assessment']
            self.assertEqual(result['reviewStatus'], 'sample-inconclusive')
            with self.assertRaisesRegex(ValueError, 'not present'):
                classify([dict(id='other', title='My best battles')], [path])


if __name__ == '__main__':
    unittest.main()
