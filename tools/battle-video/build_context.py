#!/usr/bin/env python3
"""Attach earlier, evidence-backed resource observations; never infer energy from media time."""

import argparse
import html
import json
from pathlib import Path

from video_pipeline import digest, json_lines, write_json


def living_slots(path, profile, side):
    import numpy as np
    from PIL import Image
    with Image.open(path) as source:
        if list(source.size) != profile['imageSize']:
            raise ValueError('frame dimensions differ from context profile')
        pixels = np.asarray(source.convert('RGB')).astype(float)
    states = []
    for x, y in profile['slots'][side]:
        patch = pixels[max(0,y-9):y+10, max(0,x-9):x+10]
        red = (patch[:,:,0] > 140) & (patch[:,:,0]-patch[:,:,1] > 60) & (patch[:,:,0]-patch[:,:,2] > 40)
        gray = (patch.max(axis=2) < 150) & (patch.max(axis=2)-patch.min(axis=2) < 55)
        white = (patch.min(axis=2) > 170)
        # Require a visible light HUD background; a dark/missing panel is unknown.
        if white.sum() < 8:
            states.append('unknown')
        elif red.sum() >= 30:
            states.append('alive')
        elif gray.sum() >= 6:
            states.append('fainted')
        else:
            states.append('unknown')
    count = states.count('alive') if 'unknown' not in states else None
    if count == 0:  # An active battle frame cannot have no living Pokemon on a side.
        count = None
    return dict(count=count, slots=states, status='pixel-proposal')


def build_rows(inputs, frames, annotations, profile):
    by_id = {r['id']: r for r in annotations}
    if len(by_id) != len(annotations) or set(by_id) != {r['id'] for r in inputs}:
        raise ValueError('context review must cover each example exactly once')
    timeline = {r['timestamp']: r for r in frames}
    rows = []
    for row in inputs:
        review = by_id[row['id']]
        cutoff = row['input']['timestamp']
        observed_at = review['observationAt']
        context = dict(observedAt=observed_at, frame=None, lastObservedOwnLivingCount=None,
            lastObservedOpponentLivingCount=None, lastObservedLivingBackupCount=None,
            lastObservedReadyMoveCount=None, exactEnergy=None, exactBattleTurn=None,
            remainingTeammateSpecies=None, status='unknown')
        if observed_at is None:
            if review['readyMoveCount'] is not None:
                raise ValueError('readiness requires an earlier observed frame')
        else:
            history = row['input']['frameHistory']
            allowed = {(f['timestamp'],f['path']) for f in history}
            frame = timeline.get(observed_at)
            if (frame is None or observed_at >= cutoff or (observed_at,frame['path']) not in allowed):
                raise ValueError('context evidence must be an actual earlier frame within this battle history')
            ready = review['readyMoveCount']
            if ready is not None and (type(ready) is not int or not 0 <= ready <= 2):
                raise ValueError('readiness must be 0, 1, 2 or unknown')
            own = living_slots(frame['path'], profile, 'own')
            opponent = living_slots(frame['path'], profile, 'opponent')
            if 'teamCountsAudit' in review and review['teamCountsAudit'] != [own['count'],opponent['count']]:
                raise ValueError('pixel team counts disagree with reviewed calibration frame')
            context.update(frame=frame['path'], frameSHA256=digest(Path(frame['path'])), lastObservedOwnLivingCount=own['count'],
                lastObservedOpponentLivingCount=opponent['count'],
                lastObservedLivingBackupCount=own['count']-1 if own['count'] is not None else None,
                lastObservedReadyMoveCount=ready, ownSlotEvidence=own, opponentSlotEvidence=opponent,
                readinessReview='agent-visual-reviewed' if ready is not None else 'unknown',
                status='earlier-observation', observationLagMediaSeconds=cutoff-observed_at)
        rows.append(dict(id=row['id'], battleId=row['battleId'], inputAt=cutoff, context=context))
    return rows


def render_review(path, rows):
    cards = []
    for row in rows:
        c=row['context']
        picture = f'<img src="{html.escape(Path(c["frame"]).as_uri(),quote=True)}">' if c['frame'] else '<p>No reliable earlier HUD frame.</p>'
        cards.append(f'<section><h2>{html.escape(row["id"])} · input {row["inputAt"]}</h2>{picture}'
            f'<pre>{html.escape(json.dumps(c,indent=2))}</pre></section>')
    path.write_text('<!doctype html><meta charset="utf-8"><title>Earlier battle context</title>'
        '<style>body{font:16px system-ui;max-width:1000px;margin:30px auto;padding:20px}section{border-top:1px solid #bbb;padding:20px;display:flow-root}img{width:230px;float:left;margin-right:25px}pre{white-space:pre-wrap}</style>'
        '<h1>Earlier resource observations</h1><p>All evidence precedes its decision. Team counts are pixel proposals; charge readiness is agent-reviewed or unknown. '
        'These are last observed values, not guaranteed current values. Exact energy, turns and backup identities remain unknown.</p>'+''.join(cards))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('examples',type=Path)
    parser.add_argument('--review',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    review=json.loads(args.review.read_text())
    source=json.loads((args.examples/'summary.json').read_text())
    if source['sourceSHA256'] != review['sourceSHA256']:
        parser.error('context review source differs from example source')
    if digest(args.examples/'inputs.jsonl') != review['inputSHA256']:
        parser.error('context review belongs to a different input export')
    frames=[]
    for directory in source['sourceAnalyses']:
        manifest=json.loads((Path(directory)/'manifest.json').read_text())
        if manifest['sourceSHA256'] != source['sourceSHA256']:
            parser.error('analysis source differs from examples')
        frames.extend(json_lines(Path(directory)/'ocr.jsonl'))
    inputs=list(json_lines(args.examples/'inputs.jsonl'))
    rows=build_rows(inputs,frames,review['observations'],review['profile'])
    args.output.mkdir(parents=True,exist_ok=False)
    with (args.output/'context.jsonl').open('w') as stream:
        for row in rows:stream.write(json.dumps(row)+'\n')
    render_review(args.output/'review.html',rows)
    summary=dict(sourceVideoId=source['sourceVideoId'],sourceSHA256=source['sourceSHA256'],
        inputSHA256=review['inputSHA256'],reviewSHA256=digest(args.review),examples=len(rows),
        bothTeamCountsObserved=sum(c['context']['lastObservedOwnLivingCount'] is not None and c['context']['lastObservedOpponentLivingCount'] is not None for c in rows),
        readinessObserved=sum(c['context']['lastObservedReadyMoveCount'] is not None for c in rows),
        teamCountCalibrationFrames=sum('teamCountsAudit' in item for item in review['observations']),
        exactEnergyAvailable=0,policyTrainingApproved=False,
        interpretation='Earlier visual observations; team-count pixel proposals and agent-reviewed readiness. No turn/energy inference from playback time. Backup identities unknown.')
    write_json(args.output/'summary.json',summary)
    print(json.dumps(summary,indent=2))


if __name__ == '__main__':
    main()
