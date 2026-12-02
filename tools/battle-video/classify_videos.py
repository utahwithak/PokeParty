"""Conservative, inspectable triage. Metadata is a lead, not footage validation."""

from collections import Counter
import json
import re

from video_pipeline import json_lines, write_json

DISCUSSION = {
    'season analysis': r'deep dive|season preview|season analysis|season recap',
    'move/patch changes': r'move update|patch notes|balance changes|update breakdown',
    'rankings': r'tier list|rank(?:ed|ing) every|rankings explained',
    'season explainer': r'everything.{0,45}(?:new|next).{0,15}season',
    'meta discussion': r'meta (?:analysis|discussion|breakdown)|podcast|interview',
}
BATTLE = {
    'explicit battle/showcase': r'\bbattles?\b|team showcase|battle showcase',
    'played a team': r'\bi (?:just )?(?:ran|used|tried|played)\b|let.?s play|team i use',
    'built a specific team': r'\bi (?:just )?(?:built|made).{0,45}\bteam\b',
    'battle results': r'win streak|miracle wins|elo gains|(?:hit|hits).{0,20}(?:\d{4} elo|legend)|rank.{0,5}1 in the world|hit.{0,10}#\d',
    'matchup showcase': r'sweep(?:s|er)?|thrashes|terrorizes|rips through|takes down|crushing teams|hits like a truck|core is too strong',
}
TEAM_ADVICE = r'\b(?:top|best|strong|strongest)\s+(?:\d+\s+)?(?:\w+\s+){0,3}teams?\b'
COMBAT_TEXT = {
    'incoming charged attack': r'attack incoming|use a protect shield',
    'charged attack used': r'\bused\b.{1,65}[!！]',
    'type effectiveness': r'not very effective|super effective',
    'shield blocked attack': r'\bblocked[!！]',
}


def metadata_assessment(video):
    title = (video.get('title') or '').casefold()
    # A channel's routine title suffix is not evidence of what's in the video.
    headline = title.split('|', 1)[0].strip()
    discussion = [name for name, pattern in DISCUSSION.items() if re.search(pattern, headline)]
    battle_headline = re.sub(r'\b(?:go )?battle league\b', '', headline)
    battles = [name for name, pattern in BATTLE.items() if re.search(pattern, battle_headline)]
    advice = bool(re.search(TEAM_ADVICE, headline))
    duration = video.get('duration')
    live = video.get('liveStatus') in ['is_live', 'is_upcoming']
    if live or (duration is not None and duration < 120):
        category = 'review'
        reason = 'Live/upcoming or short clip; completeness needs checking.'
    elif discussion and battles:
        category, reason = 'review', 'Both discussion and gameplay signals.'
    elif discussion:
        category, reason = 'discussion_candidate', 'Explicit analysis/update/ranking language.'
    elif battles:
        category, reason = 'battle_candidate', 'Gameplay/showcase language; footage still needs checking.'
    else:
        category, reason = 'review', 'Team advice may be discussion or gameplay.' if advice else 'Title alone is inconclusive.'
    tags = [label for label, pattern in {
        'great_league': r'great league', 'ultra_league': r'ultra league',
        'master_league': r'master league', 'special_cup': r'\bcup\b', 'mega': r'\bmega\b',
        'tournament': r'tournament',
    }.items() if re.search(pattern, title)]
    return dict(category=category, metadataCategory=category, reason=reason,
                signals=dict(battle=battles, discussion=discussion, teamAdvice=advice),
                formatHints=tags, formatVerified=False, battleFootageDetected=False,
                reviewStatus='needs-footage-check', trainingEligible=False)


def footage_evidence(directory):
    manifest = json.loads((directory / 'manifest.json').read_text())
    if manifest.get('status') != 'complete' or manifest.get('ocr', {}).get('status') != 'complete':
        raise ValueError(f'Footage check requires complete OCR: {directory}')
    identifier = manifest.get('sourceMetadata', {}).get('id')
    if not identifier:
        raise ValueError(f'Analysis lacks source video id; supply --metadata during analysis: {directory}')
    hits = []
    for frame in json_lines(directory / 'ocr.jsonl'):
        text = ' '.join(line['text'] for line in frame['lines'] if line['confidence'] >= .5).casefold()
        kinds = [name for name, pattern in COMBAT_TEXT.items() if re.search(pattern, text)]
        if kinds:
            hits.append(dict(timestamp=frame['timestamp'], kinds=kinds, text=text, frame=frame['path']))
    return identifier, dict(analysis=str(directory.resolve()), start=manifest['start'],
        duration=manifest['duration'], hits=hits, ocrBackend=manifest['ocr'].get('backend'))


def classify(videos, analyses=()):
    evidence = {}
    for directory in analyses:
        identifier, found = footage_evidence(directory)
        evidence.setdefault(identifier, []).append(found)
    known = {v['id'] for v in videos}
    if set(evidence) - known:
        raise ValueError('Analysis contains a video not present in the supplied catalog')
    results = []
    for video in videos:
        assessment = metadata_assessment(video)
        samples = evidence.get(video['id'], [])
        assessment['footageSamples'] = samples
        hits = sorted([hit for sample in samples for hit in sample['hits']], key=lambda hit: hit['timestamp'])
        # Repeated frames of one prompt aren't independent evidence. Require
        # evidence at least two seconds apart; still only flag presence, not quality.
        detected = bool(hits and hits[-1]['timestamp'] - hits[0]['timestamp'] >= 2)
        if detected:
            assessment.update(battleFootageDetected=True, reviewStatus='needs-segment-review',
                category='mixed_content' if assessment['metadataCategory'] == 'discussion_candidate' else 'battle_evidence',
                reason='Battle UI text detected at multiple times; review exact battle segments before labeling.')
        elif samples:
            assessment['reviewStatus'] = 'sample-inconclusive'
        results.append(dict(video, assessment=assessment))
    return dict(schemaVersion=1, status='complete', videos=results,
                counts=dict(Counter(v['assessment']['category'] for v in results)),
                interpretation='Unvalidated title heuristics plus optional OCR screening. No combat text in a sample does not prove absence of battles. No training labels are approved.')


def screen_catalog(args):
    args.output.mkdir(parents=True, exist_ok=False)
    source = json.loads(args.catalog.read_text())
    if source.get('status') != 'complete':
        raise ValueError('Catalog is incomplete')
    report = classify(source['videos'], args.analysis)
    report['sourceCatalog'] = str(args.catalog.resolve())
    write_json(args.output / 'screening.json', report)
    print(json.dumps(report['counts'], indent=2))
