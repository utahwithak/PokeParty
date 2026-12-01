import copy
import unittest

import numpy as np

from coach_iteration import RULES_VERSION
from paired_action_credit import ResearchAgent, paired_objective, paired_update
from public_battle_ppo import masked_probabilities


def packet():
    return dict(rulesVersion=RULES_VERSION,stochastic=True,continuations=3,prefixMismatches=0,
        featureNames=['constant'],score=0,labels=[dict(x=[1.],kind='throw',legal=[0,1,2],base=0,q=[0,1,0],
                                                    rolloutScores=[[0,1,0]]*3) for _ in range(12)])


class PairedActionCreditTests(unittest.TestCase):
    def test_corrective_loss_gradient_matches_finite_difference_with_masks(self):
        output=np.array([[.2,-.4,.1,.3],[.4,.2,-.1,-.2]])
        legal=np.array([[1,1,0],[0,1,1]],bool)
        old=masked_probabilities(output[:,:3]+.1*np.array([[1,-1,0],[0,1,-1]]),legal)
        values=np.array([[0,1,0],[0,.25,.75]])
        _,gradient,_=paired_objective(output,legal,values,old)
        for index in np.ndindex(output.shape):
            plus,minus=output.copy(),output.copy();plus[index]+=1e-6;minus[index]-=1e-6
            numerical=(paired_objective(plus,legal,values,old)[0]-paired_objective(minus,legal,values,old)[0])/2e-6
            self.assertAlmostEqual(gradient[index],numerical,places=6)
        self.assertEqual(gradient[0,2],0)
        self.assertEqual(gradient[1,0],0)

    def test_paired_credit_gives_a_rare_better_action_a_strong_corrective_gradient(self):
        output=np.array([[10.,-10.,0.,-1.]])
        legal=np.ones((1,3),bool)
        old=masked_probabilities(output[:,:3],legal)
        _,gradient,_=paired_objective(output,legal,np.array([[0.,1.,0.]]),old,entropy=0)
        self.assertLess(old[0,1],1e-8)
        self.assertLess(gradient[0,1],-1)

    def test_equal_outcomes_do_not_create_an_artificial_preferred_action(self):
        output=np.array([[.5,-.2,.1,0.]])
        legal=np.ones((1,3),bool)
        old=masked_probabilities(output[:,:3],legal)
        _,gradient,_=paired_objective(output,legal,np.full((1,3),.5),old,entropy=0)
        np.testing.assert_allclose(gradient,0,atol=1e-12)

    def test_measured_better_action_probability_increases_without_a_coach_target(self):
        learner=ResearchAgent(['constant'],hidden=8)
        before=masked_probabilities(learner.forward(np.ones((1,1)))[2][:,:3],np.ones((1,3),bool))[0,1]
        metrics=paired_update(learner,[packet()],epochs=3,lr=.001)
        after=masked_probabilities(learner.forward(np.ones((1,1)))[2][:,:3],np.ones((1,3),bool))[0,1]
        self.assertGreater(after,before)
        self.assertGreater(metrics['updates'],0)
        self.assertEqual(metrics['decisiveDecisions'],12)
        self.assertFalse(learner.model()['teacherActions'])

    def test_rejects_nonstochastic_or_incomplete_replay_evidence(self):
        changes=[dict(stochastic=False),dict(prefixMismatches=1),dict(continuations=1),dict(rulesVersion='legacy')]
        for changed in changes:
            p=packet();p.update(changed)
            with self.subTest(changed=changed),self.assertRaises(ValueError):
                paired_update(ResearchAgent(['constant']),[p])
        p=copy.deepcopy(packet());p['labels'][0]['q'][1]=None
        with self.assertRaisesRegex(ValueError,'missing legal action'):
            paired_update(ResearchAgent(['constant']),[p])
        p=copy.deepcopy(packet());p['labels'][0]['rolloutScores'][0]=[0,0,0]
        with self.assertRaisesRegex(ValueError,'mean does not match'):
            paired_update(ResearchAgent(['constant']),[p])


if __name__=='__main__':unittest.main()
