import copy
from pathlib import Path
import tempfile
import unittest

from PIL import Image, ImageDraw

from build_context import build_rows, living_slots


class ContextTests(unittest.TestCase):
    def fixture(self, path, missing=False):
        image=Image.new('RGB',(100,100),'white' if not missing else 'black')
        if not missing:
            draw=ImageDraw.Draw(image)
            for x,color in [(20,'red'),(50,'#505050'),(80,'red')]:
                draw.ellipse((x-7,43,x+7,57),fill=color)
            # Compression-like brown flecks on a fainted icon must not count alive.
            draw.rectangle((48,48,51,51),fill=(145,88,80))
        image.save(path)
        return dict(imageSize=[100,100],slots=dict(own=[[20,50],[50,50],[80,50]],opponent=[[20,50],[50,50],[80,50]]))

    def test_fainted_brown_tint_and_missing_hud(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'frame.png';profile=self.fixture(path)
            self.assertEqual(living_slots(path,profile,'own')['count'],2)
            self.fixture(path,missing=True)
            self.assertIsNone(living_slots(path,profile,'own')['count'])

    def test_earlier_evidence_only_future_frames_do_not_change_context(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'frame.png';profile=self.fixture(path)
            frame=dict(timestamp=2,path=str(path))
            inputs=[dict(id='x',battleId='b1',input=dict(timestamp=3,frameHistory=[frame]))]
            review=[dict(id='x',observationAt=2,readyMoveCount=1,teamCountsAudit=[2,2])]
            before=build_rows(inputs,[frame],review,profile)
            future=dict(timestamp=4,path='/future/does-not-exist.png')
            self.assertEqual(before,build_rows(inputs,[frame,future],review,profile))
            self.assertIsNone(before[0]['context']['exactEnergy'])
            bad=copy.deepcopy(review);bad[0]['observationAt']=4
            with self.assertRaisesRegex(ValueError,'earlier frame'):
                build_rows(inputs,[frame,future],bad,profile)
            bad=copy.deepcopy(review);bad[0]['teamCountsAudit']=[3,2]
            with self.assertRaisesRegex(ValueError,'disagree'):
                build_rows(inputs,[frame],bad,profile)

    def test_missing_context_and_cross_battle_evidence(self):
        inputs=[dict(id='x',battleId='b1',input=dict(timestamp=3,frameHistory=[]))]
        review=[dict(id='x',observationAt=None,readyMoveCount=None)]
        self.assertEqual(build_rows(inputs,[],review,{})[0]['context']['status'],'unknown')
        review[0]['observationAt']=1
        with self.assertRaisesRegex(ValueError,'earlier frame'):
            build_rows(inputs,[dict(timestamp=1,path='/other-battle.png')],review,{})


if __name__ == '__main__':
    unittest.main()
