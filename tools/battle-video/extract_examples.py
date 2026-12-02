#!/usr/bin/env python3
"""Export evidence-backed demonstration candidates, never exact simulator states."""

import argparse
from collections import Counter
import html
import json
from pathlib import Path
import re

from video_pipeline import digest, json_lines, write_json

ATTACK = re.compile(r"^([\w .'’\-]+?)\s+used\s+([\w .'’\-]+?)[!！]$", re.UNICODE)


def shield_prompt_groups(frames):
    """Propose available-shield prompts, including truncated OCR like UProtect."""
    groups = []
    for frame in frames:
        if not any(re.search(r'protect\s*shield', line['text'], re.I)
                   and .65 <= line['box'][1] <= .85 for line in frame['lines']):
            continue
        timestamp = frame['timestamp']
        if groups and timestamp - groups[-1]['lastSeen'] <= 2:
            groups[-1]['lastSeen'] = timestamp
        else:
            groups.append(dict(firstSeen=timestamp, lastSeen=timestamp))
    return groups


def audit_shield_census(frames, review):
    relevant = [f for f in frames if any(b['start'] <= f['timestamp'] <= b['end'] for b in review['battles'])]
    groups = shield_prompt_groups(relevant)
    decisions = review['decisions']
    recovered = review.get('additionalShieldOpportunities', [])
    for opportunity in recovered:
        if (not opportunity.get('reason') or not any(abs(f['timestamp']-opportunity['timestamp']) < .001 for f in relevant)):
            raise ValueError('manual shield opportunity requires a reason and actual frame')
    expected = [g['firstSeen'] for g in groups] + [r['timestamp'] for r in recovered]
    if len(set(expected)) != len(expected):
        raise ValueError('duplicate automatic/manual shield opportunity')
    if any(d['action']['type'] != 'shield' for d in decisions):
        raise ValueError('shield census requires shield-only decisions')
    times = [d.get('promptAt', d['inputAt']) for d in decisions]
    if len(times) != len(set(times)) or len(times) != len(expected):
        raise ValueError('review does not cover the detected shield prompt census exactly once')
    if any(sum(abs(t-opportunity) < .001 for t in times) != 1 for opportunity in expected):
        raise ValueError('review prompt times differ from detected shield prompts')
    return dict(detectedPromptGroups=len(groups), reviewedDecisions=len(decisions),
                manuallyRecoveredOpportunities=len(recovered), coveredOpportunityCount=len(expected),
                allDetectedGroupsCovered=True, independentRecallAudit=False)


def header_name(frame, side, header_y_range=(.05, .10)):
    for line in frame['lines']:
        x, y, width, _ = line['box']
        center = x + width / 2
        if line['confidence'] < .8 or not header_y_range[0] <= y <= header_y_range[1]:
            continue
        if not (center < .25 if side == 'own' else center > .75):
            continue
        name = re.sub(r'\bCP\s*\d+', '', line['text'], flags=re.I).strip()
        if re.fullmatch(r"[A-Za-zÀ-ž .'’\-]{3,25}", name):
            return name
    return None


def attack_events(frames):
    events = []
    last = {}
    for frame in frames:
        for line in frame['lines']:
            # The move announcement is in the upper central message box.
            if line['confidence'] < .8 or not .13 <= line['box'][1] <= .4:
                continue
            match = ATTACK.fullmatch(line['text'].strip())
            if not match:
                continue
            actor, move = match.groups()
            key = tuple(re.sub(r'\W+', '', value).casefold() for value in (actor,move))
            previous = last.get(key)
            if previous and frame['timestamp'] - previous['lastSeen'] <= 2:
                previous['lastSeen'] = frame['timestamp']
                previous['evidenceFrames'].append(frame['path'])
            else:
                event = dict(id=f'attack-{len(events):03d}', kind='charged_attack_announcement',
                    actor=actor, move=move, firstSeen=frame['timestamp'], lastSeen=frame['timestamp'],
                    evidenceFrames=[frame['path']], confidence=line['confidence'],
                    decisionTime=None, verification='ocr-proposal')
                events.append(event)
                last[key] = event
    return events


def causal_snapshot(frames, events, start, cutoff, header_y_range=(.05, .10)):
    past = [f for f in frames if start <= f['timestamp'] <= cutoff]
    if not past or abs(past[-1]['timestamp'] - cutoff) > .001:
        raise ValueError('decision input must reference an existing sampled frame')
    active = {}
    revealed = {}
    pending = {}
    for frame in past:
        for side in ['own', 'opponent']:
            name = header_name(frame, side, header_y_range)
            if not name:
                continue
            previous = pending.get(side)
            if previous and previous['name'] == name and frame['timestamp'] - previous['timestamp'] <= 1.1:
                active[side] = dict(name=name, observedAt=frame['timestamp'])
                if side == 'opponent':
                    revealed.setdefault(name, frame['timestamp'])
            pending[side] = dict(name=name, timestamp=frame['timestamp'])
    return dict(timestamp=cutoff, frame=past[-1]['path'], activeHeaderObservations=active,
        opponentSpeciesRevealed=[dict(species=name, confirmedAt=t) for name, t in revealed.items()],
        frameHistory=[dict(timestamp=f['timestamp'], path=f['path']) for f in past],
        observedChargedAttacks=[dict(actor=e['actor'], move=e['move'], firstSeen=e['firstSeen'])
                               for e in events if start <= e['firstSeen'] <= cutoff],
        exactHP=None, exactEnergy=None, exactBattleTurn=None)


def build_examples(frames, events, review):
    battles = {b['id']: b for b in review['battles']}
    ordered = sorted(battles.values(), key=lambda b: b['start'])
    if any(b['start'] < a['end'] for a,b in zip(ordered,ordered[1:])):
        raise ValueError('reviewed battle intervals overlap')
    if len({d['id'] for d in review['decisions']}) != len(review['decisions']):
        raise ValueError('duplicate reviewed decision id')
    inputs, labels, evidence = [], [], []
    for index, item in enumerate(review['decisions']):
        identifier = f'example-{index:03d}'
        battle = battles[item['battleId']]
        cutoff = item['inputAt']
        if not battle['start'] <= cutoff < item['actionEvidenceAt'] <= battle['end']:
            raise ValueError('decision or evidence crosses its reviewed battle boundary')
        if any(not any(abs(f['timestamp']-t)<.001 for f in frames) for t in [item['actionEvidenceAt'],*item['evidenceAt']]):
            raise ValueError('review evidence must reference actual sampled frames')
        snapshot = causal_snapshot(frames, events, battle['start'], cutoff,
                                   review.get('headerYRange', (.05, .10)))
        snapshot['visibleFactsReviewed'] = item['visibleFacts']
        inputs.append(dict(id=identifier, battleId=item['battleId'], input=snapshot))
        labels.append(dict(id=identifier, action=item['action'], actionEvidenceAt=item['actionEvidenceAt'],
            exactTapTime=None, reviewStatus='agent-visual-reviewed', independentReviewPending=True,
            optimality='not-established', trainingEligible=False,
            excludeFromPositiveImitation=item.get('excludeFromPositiveImitation',False)))
        evidence.append(dict(id=identifier, reviewDecisionId=item['id'], tactic=item['tactic'], rationaleSummary=item['rationaleSummary'],
            rationaleSource=review.get('rationaleSource', 'Retrospective commentary interpreted by agent; excluded from policy inputs.'),
            evidenceAt=item['evidenceAt'], observations=item['observations'],
            unknowns=item['unknowns']))
    return inputs, labels, evidence


def render_review(path, review, inputs, labels, evidence, frames):
    def escape(value):
        return html.escape(str(value), quote=True)
    def picture(timestamp):
        frame = min(frames, key=lambda f: abs(f['timestamp']-timestamp))
        return f'<figure><img src="{escape(Path(frame["path"]).as_uri())}"><figcaption>{frame["timestamp"]:.2f}s</figcaption></figure>'
    cards = []
    for features, label, proof in zip(inputs, labels, evidence, strict=True):
        before = features['input']
        cards.append(f'<section><h2>{escape(proof["tactic"])}</h2>'
            f'<p>Observed action: {escape(json.dumps(label["action"]))}. Exact tap time and optimality unknown.</p>'
            f'<p>Excluded from positive imitation: {label["excludeFromPositiveImitation"]}.</p>'
            f'<div class="frames">{picture(before["timestamp"])}{picture(label["actionEvidenceAt"])}</div>'
            f'<p>{escape(proof["rationaleSummary"])}</p><p>{escape(proof["observations"])}</p>'
            f'<p>Unknown: {escape(proof["unknowns"])}</p>'
            f'<details><summary>Input available before the action</summary><pre>{escape(json.dumps(before,indent=2))}</pre></details></section>')
    path.write_text('<!doctype html><meta charset="utf-8"><title>Battle demonstration pilot</title>'
        '<style>body{font:16px system-ui;max-width:1000px;margin:32px auto;padding:0 20px;background:#f5f6f8;color:#17202a}'
        'section{background:white;border:1px solid #ccd4dd;border-radius:12px;padding:20px;margin:24px 0}'
        '.frames{display:flex;gap:20px}figure{margin:0}img{width:220px;max-width:40vw}pre{white-space:pre-wrap;overflow-wrap:anywhere}</style>'
        f'<h1>One-video demonstration feasibility pilot</h1><p>{len(inputs)} agent-reviewed action candidates. '
        'This shows extractable behavior, not a learned improvement or a validated player style. '
        'Left: earlier input. Right: later action evidence. No example is approved for training.</p>'
        f'<p>{escape(review["provenance"])}</p>'+''.join(cards))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('analysis', type=Path)
    parser.add_argument('--additional-analysis', type=Path, action='append', default=[])
    parser.add_argument('--review', type=Path, required=True)
    parser.add_argument('--audit-shield-census', action='store_true')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    manifest = json.loads((args.analysis/'manifest.json').read_text())
    if manifest['status'] != 'complete' or manifest['ocr']['status'] != 'complete':
        parser.error('analysis must have completed OCR')
    review = json.loads(args.review.read_text())
    if manifest['sourceMetadata']['id'] != review['videoId']:
        parser.error('review belongs to a different source video')
    args.output.mkdir(parents=True, exist_ok=False)
    frames = list(json_lines(args.analysis/'ocr.jsonl'))
    for directory in args.additional_analysis:
        other = json.loads((directory/'manifest.json').read_text())
        if (other['status'] != 'complete' or other['ocr']['status'] != 'complete'
                or other['sourceSHA256'] != manifest['sourceSHA256'] or other['crop'] != manifest['crop']):
            parser.error('additional analysis must have complete OCR of the same source and crop')
        frames.extend(json_lines(directory/'ocr.jsonl'))
    frames.sort(key=lambda f:f['timestamp'])
    if any(b['timestamp'] <= a['timestamp'] for a,b in zip(frames,frames[1:])):
        parser.error('OCR timeline is not strictly ordered')
    events = attack_events(frames)
    if args.audit_shield_census:
        write_json(args.output/'census-audit.json', audit_shield_census(frames, review))
    inputs, labels, evidence = build_examples(frames, events, review)
    write_json(args.output/'events.json', events)
    for name, rows in [('inputs',inputs),('labels',labels),('evidence',evidence)]:
        with (args.output/f'{name}.jsonl').open('w') as stream:
            for row in rows:
                stream.write(json.dumps(row,ensure_ascii=False)+'\n')
    render_review(args.output/'review.html', review, inputs, labels, evidence, frames)
    summary = dict(sourceVideoId=review['videoId'], sourceSHA256=manifest['sourceSHA256'],
        reviewSHA256=digest(args.review), frames=len(frames), attackAnnouncements=len(events),
        reviewedBattleSequences=len(review['battles']), demonstrationCandidates=len(inputs),
        actions=dict(Counter(l['action']['type'] for l in labels)), trainingApproved=0,
        excludedFromPositiveImitation=sum(l['excludeFromPositiveImitation'] for l in labels),
        supports=['Observed action demonstrations with source frames and partial public histories.',
                  'Tactical hypotheses for later simulator tests and held-out evaluation.'],
        doesNotEstablish=['Exact simulator states, energy, turn timing or optimal actions.',
                         'A general player style or improvement against the coach.'],
        sourceAnalyses=[str(d.resolve()) for d in [args.analysis,*args.additional_analysis]])
    write_json(args.output/'summary.json', summary)
    print(json.dumps(summary,indent=2))


if __name__ == '__main__':
    main()
