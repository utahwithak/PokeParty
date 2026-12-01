#!/usr/bin/env python3
"""Audit local roster provenance before treating observations as meta frequencies."""

import argparse
from collections import Counter
import json
from pathlib import Path

from start_verified_training import digest


def audit(recordings, banks_path, ranks_path):
    lengths, sources, context_fields = Counter(), Counter(), Counter()
    files, malformed, complete = {}, [], 0
    with_format = 0
    for path in sorted(recordings.glob('*/opponents.json')):
        files[str(path)] = digest(path)
        session_path = path.parent / 'session.json'
        session = {}
        if session_path.exists():
            files[str(session_path)] = digest(session_path)
            session = json.loads(session_path.read_text())
        try:
            team = json.loads(path.read_text())
            if not isinstance(team, list) or any(not isinstance(m.get('speciesId'), str) for m in team):
                raise ValueError('invalid roster')
            lengths[len(team)] += 1
            canonical = {m['speciesId'].removesuffix('_shadow') for m in team}
            complete += len(team) == 3 and len(canonical) == 3
            sources[session.get('source', 'unknown')] += 1
            context_fields.update(session.keys())
            with_format += bool(session.get('formatId') or (session.get('cup') and session.get('cp')))
        except (ValueError, TypeError, AttributeError) as error:
            malformed.append(dict(path=str(path), error=str(error)))
    ranks = json.loads(ranks_path.read_text())
    top = {r['speciesId'] for r in ranks[:10]}
    banks = json.loads(banks_path.read_text())
    distributions = {}
    for name, teams in banks.items():
        species = [m['speciesId'] for t in teams for m in t]
        distributions[name] = dict(teams=len(teams), members=len(species),
            topTenMembers=sum(s in top for s in species),
            topTenShare=sum(s in top for s in species) / len(species))
    return dict(recordings=dict(sessions=len(files) - sum(p.endswith('session.json') for p in files),
                    rosterLengths=dict(lengths), threeDistinctListedSpecies=complete, sources=dict(sources),
                    sessionsWithExplicitFormat=with_format, sessionFieldCounts=dict(context_fields), malformed=malformed),
                simulatedRosterBanks=distributions,
                inputSHA256=dict(recordingFiles=files, teamBanks=digest(banks_path), rankings=digest(ranks_path)),
                interpretation='Listed species are not independently verified complete opponent teams, lead order or format labels.',
                frequencyModelReady=False,
                missingEvidence=['Verified league/cup/CP and battle identity for each eligible observation.',
                    'Verified species/forms, reveal/lead order and complete-team status; deduplicate repeated captures.',
                    'Account for unrevealed teams rather than treating early-ended games as negative teammate examples.',
                    'Time/roster-separated prediction calibration and battle evaluation.'],
                restriction='Generated roster banks measure the simulator distribution, not real player usage.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--recordings', type=Path, required=True)
    parser.add_argument('--banks', type=Path, required=True)
    parser.add_argument('--rankings', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    report = audit(args.recordings, args.banks, args.rankings)
    with args.output.open('x') as stream:
        stream.write(json.dumps(report, indent=2) + '\n')
    print(json.dumps({k: report[k] for k in ['recordings', 'simulatedRosterBanks', 'frequencyModelReady']}, indent=2))


if __name__ == '__main__':
    main()
