import copy
import unittest

from evaluate_context import BASE,TEAM,ENERGY,fit_categorical
from evaluate_resource_recording import frozen_predictor


class FrozenResourceTests(unittest.TestCase):
    def test_frozen_counts_match_development_predictor_with_unknown_categories(self):
        names=BASE+TEAM+ENERGY
        train=[dict(y=y,values={name:value for name in names}) for y,value in [(False,'a'),(True,'b'),(True,'b')]]
        model=dict(featureNames=list(names),alpha=1,trainingDecisions=3,classCounts=dict(decline=1,shield=2),
            features={name:[dict(value='a',decline=1,shield=0),dict(value='b',decline=0,shield=2)] for name in names})
        frozen=frozen_predictor(model);development=fit_categorical(train,names)
        for value in ['a','b','unknown','unseen']:
            values={name:value for name in names}
            self.assertEqual(frozen(values),development(values))
        altered=copy.deepcopy(model);altered['features'][names[0]][0]['shield']=-1
        with self.assertRaisesRegex(ValueError,'feature counts'):
            frozen_predictor(altered)


if __name__ == '__main__':
    unittest.main()
