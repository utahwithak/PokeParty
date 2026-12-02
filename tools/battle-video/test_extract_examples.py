import copy
import json
import unittest

from extract_examples import attack_events, audit_shield_census, build_examples, causal_snapshot, shield_prompt_groups


def frame(timestamp, opponent, text=None):
    lines = [dict(text='Shelgon', confidence=.99, box=[.03,.067,.13,.02]),
             dict(text=opponent, confidence=.99, box=[.8,.067,.16,.02])]
    if text:
        lines.append(dict(text=text, confidence=.99, box=[.2,.22,.6,.03]))
    return dict(timestamp=timestamp, path=f'{timestamp}.jpg', lines=lines)


class ExampleExtractionTests(unittest.TestCase):
    def test_manual_prompt_recovery_is_explicit_and_cannot_duplicate_detected_events(self):
        frames=[dict(timestamp=10,lines=[dict(text='Use a Protect Shield?',box=[.2,.71,.6,.02])]),
                dict(timestamp=15,lines=[dict(text='Attack incoming!',box=[.2,.2,.6,.02])])]
        review=dict(battles=[dict(start=0,end=20)],decisions=[
            dict(action=dict(type='shield'),inputAt=t) for t in [10,15]],
            additionalShieldOpportunities=[dict(timestamp=15,reason='Prompt missed; later own shield animation verified.')])
        self.assertEqual(audit_shield_census(frames,review)['manuallyRecoveredOpportunities'],1)
        review['additionalShieldOpportunities'][0]['timestamp']=10
        with self.assertRaisesRegex(ValueError,'duplicate'):
            audit_shield_census(frames,review)
        review['additionalShieldOpportunities'][0]=dict(timestamp=15,reason='')
        with self.assertRaisesRegex(ValueError,'reason and actual frame'):
            audit_shield_census(frames,review)

    def test_video_specific_header_positions_keep_causal_history(self):
        frames=[frame(10,'Gyarados'),frame(10.5,'Gyarados'),frame(11,'Vigoroth')]
        for row in frames:
            for line in row['lines']:
                line['box'][1]=.035
        snapshot=causal_snapshot(frames,[],10,10.5,header_y_range=(.02,.06))
        self.assertEqual(snapshot['activeHeaderObservations']['opponent']['name'],'Gyarados')
        self.assertNotIn('Vigoroth',json.dumps(snapshot))

    def test_shield_census_includes_truncated_prompts_but_excludes_zero_shields(self):
        def prompt(t, text, y=.71):
            return dict(timestamp=t, lines=[dict(text=text, confidence=.9, box=[.2,y,.6,.02])])
        frames = [prompt(10,'Attack incoming! Use a Protect Shield?'),
                  prompt(10.52,'Attack incoming! Use a Protect Shield?'),
                  prompt(16,'UProtect Shield?'),
                  prompt(22,'No Protect Shields remaining!',.46)]
        self.assertEqual(shield_prompt_groups(frames),
                         [dict(firstSeen=10,lastSeen=10.52),dict(firstSeen=16,lastSeen=16)])
        review = dict(battles=[dict(start=0,end=30)],decisions=[
            dict(action=dict(type='shield'),inputAt=10),
            dict(action=dict(type='shield'),inputAt=15,promptAt=16)])
        self.assertEqual(audit_shield_census(frames,review)['reviewedDecisions'],2)
        review['decisions'].pop()
        with self.assertRaisesRegex(ValueError,'exactly once'):
            audit_shield_census(frames,review)

    def test_duplicates_merge_but_later_same_move_remains_a_new_cast(self):
        frames = [frame(10,'Kecleon','Lunatone used Weather Ball!'),
                  frame(10.52,'Kecleon','Lunatone used WeatherBall!'),
                  frame(16,'Kecleon','Lunatone used Weather Ball!')]
        events = attack_events(frames)
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0]['lastSeen'], 10.52)
        self.assertIsNone(events[0]['decisionTime'])

    def test_future_species_and_charged_moves_never_enter_inputs(self):
        frames = [frame(10,'Throh'),frame(10.52,'Throh'),frame(11.04,'Kecleon'),
                  frame(11.56,'Kecleon'),frame(12.08,'Girafarig','Kecleon used Ice Beam!'),
                  frame(12.60,'Girafarig')]
        events = attack_events(frames)
        before = causal_snapshot(frames, events, 10, 11.56)
        self.assertNotIn('Girafarig',json.dumps(before))
        self.assertNotIn('Ice Beam',json.dumps(before))
        self.assertEqual([s['species'] for s in before['opponentSpeciesRevealed']],['Throh','Kecleon'])
        changed=copy.deepcopy(frames)
        changed[-1]=frame(12.60,'A future opponent','A future opponent used A future move!')
        self.assertEqual(before,causal_snapshot(changed,attack_events(changed),10,11.56))
        reset = causal_snapshot(frames,events,12.08,12.60)
        self.assertNotIn('Throh',json.dumps(reset))

    def test_annotation_and_future_proof_stay_outside_feature_file(self):
        frames = [frame(10,'Kecleon'),frame(10.52,'Kecleon'),frame(11.04,'Kecleon','Kecleon used Ice Beam!')]
        item = dict(id='shield',battleId='b1',inputAt=10.52,actionEvidenceAt=11.04,
                    action=dict(type='shield',use=True), visibleFacts=dict(incomingMoveKnown=False),
                    evidenceAt=[11.04],tactic='Protect farm',rationaleSummary='Future Ice Beam explanation',
                    observations='Shield then attack',unknowns=['Energy'])
        review = dict(battles=[dict(id='b1',start=10,end=12)],decisions=[item])
        inputs,labels,evidence=build_examples(frames,attack_events(frames),review)
        self.assertNotIn('Ice Beam',json.dumps(inputs))
        self.assertEqual(inputs[0]['id'],'example-000')
        self.assertNotIn('shield',inputs[0]['id'])
        self.assertIn('Ice Beam',json.dumps(evidence))
        self.assertFalse(labels[0]['trainingEligible'])
        self.assertTrue(labels[0]['independentReviewPending'])
        bad=copy.deepcopy(review);bad['decisions'][0]['actionEvidenceAt']=13
        with self.assertRaisesRegex(ValueError,'boundary'):
            build_examples(frames,[],bad)
        bad=copy.deepcopy(review);bad['decisions'][0]['evidenceAt']=[11.2]
        with self.assertRaisesRegex(ValueError,'actual sampled'):
            build_examples(frames,[],bad)


if __name__ == '__main__':
    unittest.main()
