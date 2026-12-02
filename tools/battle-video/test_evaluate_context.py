import copy
import json
from pathlib import Path
import tempfile
import unittest

from evaluate_context import BASE, TEAM, ENERGY, ablation, joined_records
from video_pipeline import digest


class ContextAblationTests(unittest.TestCase):
    def test_context_join_rejects_future_and_unbound_resource_values(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary);examples=root/'examples';context=root/'context'
            examples.mkdir();context.mkdir()
            frame=dict(timestamp=1,path='/earlier.png')
            facts=dict(ownActive='Shelgon',opponentActive='Kecleon',ownHealthBand='green',
                opponentHealthBand='red',availableOwnShields=2,shieldPromptVisible=True,incomingMoveKnown=False)
            (examples/'inputs.jsonl').write_text(json.dumps(dict(id='x',battleId='b1',
                input=dict(timestamp=2,frameHistory=[frame],visibleFactsReviewed=facts)))+'\n')
            (examples/'labels.jsonl').write_text(json.dumps(dict(id='x',action=dict(type='shield',use=True),actionEvidenceAt=3))+'\n')
            (examples/'summary.json').write_text(json.dumps(dict(sourceVideoId='video',sourceSHA256='source')))
            (context/'summary.json').write_text(json.dumps(dict(sourceSHA256='source',inputSHA256=digest(examples/'inputs.jsonl'))))
            row=dict(id='x',battleId='b1',inputAt=2,context=dict(observedAt=1,frame='/earlier.png',
                lastObservedOwnLivingCount=2,lastObservedOpponentLivingCount=1,lastObservedReadyMoveCount=None))
            path=context/'context.jsonl';path.write_text(json.dumps(row)+'\n')
            self.assertEqual(joined_records(examples,context)[0]['values'][ENERGY[0]],'unknown')
            row['context']['observedAt']=2;path.write_text(json.dumps(row)+'\n')
            with self.assertRaisesRegex(ValueError,'earlier evidence'):
                joined_records(examples,context)
            row['context']['observedAt']=None;path.write_text(json.dumps(row)+'\n')
            with self.assertRaisesRegex(ValueError,'without evidence'):
                joined_records(examples,context)

    def test_context_ablation_uses_no_names_and_test_labels_do_not_change_predictions(self):
        def record(i,y):
            values=dict(zip(BASE+TEAM+ENERGY,['green','red','2','2','1','unknown'],strict=True))
            return dict(id=str(i),battleId=str(i),y=y,values=values)
        train=[record(0,False),record(1,True),record(2,True)]
        test=[record(3,True),record(4,False)]
        before=ablation(train,test)
        changed=copy.deepcopy(test)
        for row in changed:
            row['y']=not row['y']
            row['values']['futureMove']='Future move'
            row['values']['ownActive']='Future species'
        after=ablation(train,changed)
        self.assertEqual([r['predictions'] for r in before['predictions']],
                         [r['predictions'] for r in after['predictions']])
        self.assertNotIn('ownActive',str(before['featureSets']))
        self.assertEqual(before['metrics']['plus_charge_readiness']['decisions'],2)


if __name__ == '__main__':
    unittest.main()
