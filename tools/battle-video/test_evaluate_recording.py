import json
from pathlib import Path
import tempfile
import unittest

import evaluate_behavior
from evaluate_recording import run_evaluation
from video_pipeline import digest


class IndependentRecordingTests(unittest.TestCase):
    def test_frozen_training_and_held_out_recording_are_enforced(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name, video in [('train','source-a'),('test','source-b')]:
                directory=root/name;directory.mkdir()
                features=dict(ownActive='Shelgon',opponentActive='Kecleon',ownHealthBand='green',
                    opponentHealthBand='red',availableOwnShields=2,shieldPromptVisible=True,incomingMoveKnown=False)
                (directory/'inputs.jsonl').write_text(json.dumps(dict(id='example-000',battleId='b1',
                    input=dict(timestamp=1,visibleFactsReviewed=features)))+'\n')
                (directory/'labels.jsonl').write_text(json.dumps(dict(id='example-000',
                    action=dict(type='shield',use=True),actionEvidenceAt=2))+'\n')
                (directory/'summary.json').write_text(json.dumps(dict(sourceVideoId=video,sourceSHA256=video)))
            protocol=dict(trainingExamples=str(root/'train'),trainingVideoId='source-a',
                trainingInputSHA256=digest(root/'train/inputs.jsonl'),trainingLabelSHA256=digest(root/'train/labels.jsonl'),
                evaluatorSHA256=digest(Path(evaluate_behavior.__file__)),features=list(evaluate_behavior.FEATURES))
            path=root/'protocol.json';path.write_text(json.dumps(protocol))
            before=run_evaluation(path,root/'test')
            self.assertEqual(before['trainingBattles'],['source-a/b1'])
            self.assertEqual(before['evaluationBattles'],['source-b/b1'])
            self.assertEqual(before['choicesWithUnseenOwnSpecies'],0)
            self.assertEqual(before['predictionCounts']['majority'],{'shield':1})
            label=json.loads((root/'test/labels.jsonl').read_text());label['action']['use']=False
            (root/'test/labels.jsonl').write_text(json.dumps(label)+'\n')
            after=run_evaluation(path,root/'test')
            self.assertEqual(before['predictions'][0]['predictions'],after['predictions'][0]['predictions'])
            protocol['evaluatorSHA256']='changed-code'
            path.write_text(json.dumps(protocol))
            with self.assertRaisesRegex(ValueError,'classifier code differs'):
                run_evaluation(path,root/'test')
            protocol['evaluatorSHA256']=digest(Path(evaluate_behavior.__file__))
            path.write_text(json.dumps(protocol))
            with self.assertRaisesRegex(ValueError,'different source'):
                run_evaluation(path,root/'train')
            (root/'train/labels.jsonl').write_text(json.dumps(label)+'\n')
            with self.assertRaisesRegex(ValueError,'training data differs'):
                run_evaluation(path,root/'test')


if __name__ == '__main__':
    unittest.main()
