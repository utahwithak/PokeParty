#!/usr/bin/env python3
"""Bounded, recording-held-out development test of public matchup/threat features."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re

from evaluate_behavior import score_predictions
from evaluate_context import joined_records, fit_categorical, BASE, TEAM, ENERGY
from extract_examples import header_name
from video_pipeline import digest, json_lines, write_json

RESOURCE = BASE + TEAM + ENERGY
MATCHUP = ('incomingStabEffectiveness', 'outgoingStabEffectiveness')
THREAT = ('possibleCheapChargedPower', 'possibleMaxChargedPower',
          'previouslyRevealedChargedPower')
MODELS = {'resource_context': RESOURCE, 'plus_matchup': RESOURCE + MATCHUP,
          'plus_matchup_and_threat': RESOURCE + MATCHUP + THREAT}


def normalize(value):
    return re.sub(r'[^a-z0-9]', '', value.casefold())


class Catalog:
    def __init__(self, game_master, type_chart):
        self.species = {r['speciesId']: r for r in game_master['pokemon']}
        self.moves = {r['moveId']: r for r in game_master['moves']}
        self.names = {}
        for row in game_master['pokemon']:
            name = normalize(row['speciesName'].split(' (')[0])
            self.names.setdefault(name, []).append(row)
        self.traits = {}
        for name, arguments in re.findall(r'case "([a-z]+)": Traits\(([^\n]*)\)', type_chart):
            self.traits[name] = {
                key: set(re.findall(r'"([a-z]+)"', values))
                for key, values in re.findall(r'(weaknesses|resistances|immunities): \[([^\]]*)\]', arguments)
            }
        if len(self.traits) != 18:
            raise ValueError('expected all 18 project type-chart entries')

    def resolve(self, name, species_id=None):
        candidates = self.names.get(normalize(name), [])
        if species_id is not None:
            if species_id not in {r['speciesId'] for r in candidates}:
                raise ValueError('reviewed form does not belong to visible species')
            candidates = [self.species[species_id]]
        types = {tuple(sorted(t for t in r['types'] if t != 'none')) for r in candidates}
        if len(types) != 1:
            return None
        return dict(types=next(iter(types)),
                    chargedMoves=sorted({m for r in candidates for m in r['chargedMoves']}),
                    candidateIds=sorted(r['speciesId'] for r in candidates))

    def effectiveness(self, attack_type, defender_types):
        result = 1.
        for defender_type in defender_types:
            traits = self.traits[defender_type]
            if attack_type in traits.get('weaknesses', set()):
                result *= 1.600000023841858
            elif attack_type in traits.get('resistances', set()):
                result *= .625
            elif attack_type in traits.get('immunities', set()):
                result *= .390625
        return result

    def adjusted_power(self, move, attacker, defender):
        return (move['power'] * (1.2 if move['type'] in attacker['types'] else 1)
                * self.effectiveness(move['type'], defender['types']))


def effectiveness_band(value):
    if value < .99:
        return 'resisted'
    if value <= 1.01:
        return 'neutral'
    return 'super-effective' if value <= 1.61 else 'double-super-effective'


def power_band(values):
    if not values:
        return 'unknown'
    value = max(values)
    return 'low' if value < 40 else 'medium' if value < 80 else 'high' if value < 120 else 'very-high'


def public_features(row, catalog, frames, header_range, overrides):
    """Read only current reviewed public species and same-battle earlier evidence."""
    state = row['input']
    cutoff = state['timestamp']
    facts = state['visibleFactsReviewed']
    allowed = {(f['timestamp'], f['path']) for f in state['frameHistory'] if f['timestamp'] < cutoff}
    if any(p not in frames or frames[p]['timestamp'] != t for t, p in allowed):
        raise ValueError('history frame missing or timestamp differs from OCR evidence')
    earlier = [frames[p] for _, p in sorted(allowed)]
    entities, evidence = {}, {}
    for side in ('own', 'opponent'):
        name = facts[f'{side}Active']
        override = overrides.get((row['id'], side))
        species_id = None
        if override:
            if ((override['observedAt'], override['frame']) not in allowed
                    or digest(Path(override['frame'])) != override['frameSHA256']):
                raise ValueError('form review must use an unchanged strictly earlier same-battle frame')
            species_id = override['speciesId']
        entities[side] = catalog.resolve(name, species_id)
        evidence[side] = entities[side]
    own, opponent = entities['own'], entities['opponent']
    values = {name: 'unknown' for name in MATCHUP + THREAT}
    if own and opponent:
        values[MATCHUP[0]] = effectiveness_band(max(catalog.effectiveness(t, own['types']) for t in opponent['types']))
        values[MATCHUP[1]] = effectiveness_band(max(catalog.effectiveness(t, opponent['types']) for t in own['types']))
        legal = [catalog.moves[m] for m in opponent['chargedMoves'] if m in catalog.moves
                 and m not in ('RETURN', 'FRUSTRATION') and catalog.moves[m].get('energy', 0) > 0]
        values[THREAT[0]] = power_band([catalog.adjusted_power(m, opponent, own) for m in legal if m['energy'] <= 45])
        values[THREAT[1]] = power_band([catalog.adjusted_power(m, opponent, own) for m in legal])
        # The announcement actor does not identify a side when our side has also
        # shown that species. Do not turn an ambiguous earlier actor into a reveal.
        own_names = {normalize(facts['ownActive'])}
        own_names.update(normalize(name) for f in earlier
                         if (name := header_name(f, 'own', header_range)))
        move_names = {}
        for move in catalog.moves.values():
            move_names.setdefault(normalize(move['name']), []).append(move)
        revealed, special_moves = [], []
        if normalize(facts['opponentActive']) not in own_names:
            for event in state['observedChargedAttacks']:
                if (not state['frameHistory'][0]['timestamp'] <= event['firstSeen'] < cutoff
                        or normalize(event['actor']) != normalize(facts['opponentActive'])):
                    continue
                # Ambiguous display names (e.g. Weather Ball) remain unknown.
                possible = [m for m in move_names.get(normalize(event['move']), [])
                            if m['moveId'] in opponent['chargedMoves'] and m.get('energy', 0) > 0]
                powers = {round(catalog.adjusted_power(m, opponent, own), 6) for m in possible}
                if len(powers) == 1:
                    revealed.append(next(iter(powers)))
                    special_moves.extend(m for m in possible if m['moveId'] in ('RETURN', 'FRUSTRATION'))
        values[THREAT[2]] = power_band(revealed)
        if special_moves:
            values[THREAT[0]] = power_band([catalog.adjusted_power(m, opponent, own)
                                            for m in legal + special_moves if m['energy'] <= 45])
            values[THREAT[1]] = power_band([catalog.adjusted_power(m, opponent, own) for m in legal + special_moves])
    return values, evidence


def load_sources(protocol, catalog, forms):
    groups, evidence = {}, []
    for source in protocol['sources']:
        examples, context = Path(source['examples']), Path(source['context'])
        for path, key in [(examples/'inputs.jsonl', 'inputSHA256'),
                          (examples/'labels.jsonl', 'labelSHA256'),
                          (context/'context.jsonl', 'contextSHA256')]:
            if digest(path) != source[key]:
                raise ValueError('source inputs/labels/context differ from the fixed experiment')
        summary = json.loads((examples/'summary.json').read_text())
        review = json.loads(Path(source['review']).read_text())
        frame_map = {}
        for directory in summary['sourceAnalyses']:
            manifest = json.loads((Path(directory)/'manifest.json').read_text())
            if manifest['sourceSHA256'] != summary['sourceSHA256']:
                raise ValueError('OCR analysis belongs to another source')
            for frame in json_lines(Path(directory)/'ocr.jsonl'):
                if frame['path'] in frame_map:
                    raise ValueError('duplicate OCR evidence frame')
                frame_map[frame['path']] = frame
        overrides = {}
        for entry in forms.get(source['name'], []):
            key = entry['id'], entry['side']
            if key in overrides:
                raise ValueError('duplicate form override')
            overrides[key] = entry
        inputs = list(json_lines(examples/'inputs.jsonl'))
        if any(i not in {r['id'] for r in inputs} or side not in ('own', 'opponent') for i, side in overrides):
            raise ValueError('unknown form-review example/side')
        records = joined_records(examples, context)
        for row, record in zip(inputs, records, strict=True):
            features, resolution = public_features(row, catalog, frame_map,
                review.get('headerYRange', [.05, .10]), overrides)
            record['values'].update(features)
            evidence.append(dict(id=record['id'], source=source['name'], features=features,
                                 catalogResolution=resolution))
        groups[source['name']] = records
    return groups, evidence


def recording_folds(groups):
    """Fit the fixed candidates using only the other recordings' labels."""
    folds, all_predictions = [], []
    for held_out, test in groups.items():
        train = [r for name, rows in groups.items() if name != held_out for r in rows]
        if not train or not test:
            raise ValueError('need nonempty recording holdouts and training data')
        majority = sum(r['y'] for r in train) > len(train)/2
        predictors = {name: fit_categorical(train, features) for name, features in MODELS.items()}
        predictions = [dict(id=r['id'], battleId=r['battleId'], observedShield=r['y'],
            predictions={'training_majority': majority,
                         **{name: predict(r['values']) for name, predict in predictors.items()}}) for r in test]
        folds.append(dict(heldOutRecording=held_out, trainingRecordings=[s for s in groups if s != held_out],
            trainingDecisions=len(train), evaluationDecisions=len(test), metrics=score_predictions(predictions)))
        all_predictions.extend(predictions)
    return folds, all_predictions


def success(folds, criteria):
    full = 'plus_matchup_and_threat'
    improvements = [f['metrics'][full]['balancedAccuracy'] - f['metrics']['resource_context']['balancedAccuracy'] for f in folds]
    beats = sum(f['metrics'][full]['balancedAccuracy'] > f['metrics']['training_majority']['balancedAccuracy'] for f in folds)
    gain = sum(improvements)/len(improvements)
    worst = min(improvements)
    return dict(passed=(gain >= criteria['macroBalancedAccuracyGainOverResourceAtLeast']
                       and beats >= criteria['beatsMajorityBalancedAccuracyOnAtLeastRecordings']
                       and worst >= -criteria['maxPerRecordingBalancedAccuracyRegressionVersusResource']),
                macroBalancedAccuracyGain=gain, recordingsBeatingMajority=beats,
                worstRecordingGainVersusResource=worst)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--protocol', type=Path, required=True)
    parser.add_argument('--forms-review', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    protocol = json.loads(args.protocol.read_text())
    for path, key in [(Path(protocol['gameMaster']), 'gameMasterSHA256'),
                      (Path(protocol['typeChart']), 'typeChartSHA256')]:
        if digest(path) != protocol[key]:
            parser.error('catalog or type chart differs from fixed experiment')
    catalog = Catalog(json.loads(Path(protocol['gameMaster']).read_text()), Path(protocol['typeChart']).read_text())
    groups, evidence = load_sources(protocol, catalog, json.loads(args.forms_review.read_text()))
    folds, predictions = recording_folds(groups)
    report = dict(status='development-on-inspected-recordings', method=protocol['method'],
        protocolSHA256=digest(args.protocol), evaluatorSHA256=digest(Path(__file__)),
        formsReviewSHA256=digest(args.forms_review), featureSets={k:list(v) for k,v in MODELS.items()},
        folds=folds, decisions=len(predictions), metrics=score_predictions(predictions),
        coverage={source:{name:sum(r['features'][name] != 'unknown' for r in evidence if r['source']==source)
                          for name in MATCHUP+THREAT} for source in groups},
        successCriteria=protocol['successCriteria'], decision=success(folds, protocol['successCriteria']),
        predictions=predictions, hyperparameterSearch=False, policyTrainingStarted=False,
        interpretation='Recording-held-out development diagnostic on manually reviewed partial observations. Type-adjusted power is a catalog possibility index, not actual incoming damage or move knowledge. No clean independent validation, action optimality or coach-strength claim.')
    args.output.mkdir(parents=True, exist_ok=False)
    write_json(args.output/'evaluation.json', report)
    write_json(args.output/'feature-evidence.json', evidence)
    print(json.dumps({k:v for k,v in report.items() if k not in ('predictions','folds')}, indent=2))


if __name__ == '__main__':
    main()
