#!/usr/bin/env python3
"""Inventory/download recordings and produce timestamped frames, OCR and speech.

Raw observations only: these outputs are not verified battle states or training
labels. All subprocess arguments are passed without a shell.
"""

import argparse
import hashlib
import importlib.util
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import wave

ROOT = Path(__file__).resolve().parent
SHOWINFO = re.compile(r"\bn:\s*(\d+).*?\bpts_time:\s*([-+\d.eE]+)")


def write_json(path, data):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(data, indent=2, ensure_ascii=False) + '\n')
    temporary.replace(path)


def json_lines(path):
    with path.open() as source:
        for line in source:
            if line.strip():
                yield json.loads(line)


def require(name):
    sibling = Path(sys.executable).parent / name
    executable = str(sibling) if sibling.is_file() else shutil.which(name)
    if not executable:
        raise ValueError(f'{name} is required; see the Battle video section in README.md')
    return executable


def run(command, log=None):
    if log:
        with log.open('w') as stream:
            subprocess.run(list(map(str, command)), stdout=stream, stderr=subprocess.STDOUT, check=True)
    else:
        return subprocess.check_output(list(map(str, command)), text=True)


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(block)
    return checksum.hexdigest()


def catalog(args):
    args.output.mkdir(parents=True, exist_ok=False)
    manifest = dict(status='running', channels=args.channel, limitPerChannel=args.limit, videos=[])
    write_json(args.output / 'catalog.json', manifest)
    try:
        for index, url in enumerate(args.channel):
            command = [require('yt-dlp'), '--ignore-config', '--flat-playlist', '--dump-single-json',
                       '--skip-download', '--playlist-end', str(args.limit), '--', url]
            write_json(args.output / f'channel-{index}-command.json', command)
            raw = json.loads(run(command))
            write_json(args.output / f'channel-{index}.json', raw)
            for item in raw.get('entries', []):
                if not item:
                    continue
                manifest['videos'].append(dict(channelURL=url, id=item.get('id'), title=item.get('title'),
                    url=item.get('webpage_url') or item.get('url'), duration=item.get('duration'),
                    liveStatus=item.get('live_status'), description=item.get('description'),
                    channel=item.get('channel') or raw.get('channel')))
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        write_json(args.output / 'catalog.json', manifest)
    print(f"Cataloged {len(manifest['videos'])} videos in {args.output}")


def download(args):
    args.output.mkdir(parents=True, exist_ok=True)
    # Bounded per supplied URL, so a channel cannot trigger an unbounded download.
    for index, url in enumerate(args.url):
        stamp = f'{time.time_ns()}-{index}'
        command = [require('yt-dlp'), '--ignore-config', '--no-overwrites',
            '--playlist-end', str(args.limit), '--download-archive', str(args.output / 'archive.txt'),
            '--write-info-json', '--write-subs', '--write-auto-subs', '--sub-langs', args.sub_languages,
            '--sub-format', 'vtt', '--retries', '3', '--fragment-retries', '3',
            '-f', f'bv*[height<=?{args.max_height}]+ba/b[height<=?{args.max_height}]',
            '--merge-output-format', 'mkv', '-P', str(args.output.resolve()),
            '-o', '%(extractor_key)s_%(id)s/source.%(ext)s', '--', url]
        if getattr(args, 'cookies', None):
            if not args.cookies.is_file():
                raise ValueError('cookies file does not exist')
            command[1:1] = ['--cookies', str(args.cookies.resolve())]
        if getattr(args, 'cookies_from_browser', None):
            command[1:1] = ['--cookies-from-browser', args.cookies_from_browser]
        write_json(args.output / f'download-{stamp}-command.json', command)
        run(command, args.output / f'download-{stamp}.log')
    print(f'Downloads, source metadata and available captions: {args.output}')


def crop_value(value):
    try:
        x, y, width, height = map(int, value.split(':'))
        if x < 0 or y < 0 or width < 1 or height < 1:
            raise ValueError()
    except ValueError:
        raise argparse.ArgumentTypeError('crop must be x:y:width:height in pixels, from the top left')
    return x, y, width, height


def frame_records(log, frames, start):
    expected = 0
    with log.open() as stream:
        for line in stream:
            match = SHOWINFO.search(line)
            if match:
                index, timestamp = int(match[1]), start + float(match[2])
                path = frames / f'{index:08d}.jpg'
                if index != expected or not path.is_file() or not math.isfinite(timestamp):
                    raise ValueError('frame output does not match decoded presentation timestamps')
                expected += 1
                yield dict(index=index, timestamp=timestamp, path=str(path.resolve()))


def extract_frames(args, output):
    frames = output / 'frames'
    frames.mkdir()
    filters = []
    if args.duration is not None:
        filters.append(f'trim=end={args.duration:.12g}')
    if not args.every_frame:
        # Select existing frames; never synthesize duplicate frames or infer times from frame rate.
        filters.append(f"select='isnan(prev_selected_t)+gte(t-prev_selected_t,{1 / args.fps:.12g})'")
    if args.crop:
        x, y, width, height = args.crop
        filters.append(f'crop={width}:{height}:{x}:{y}')
    filters.append('showinfo')
    command = [require('ffmpeg'), '-hide_banner', '-nostdin', '-n', '-ss', str(args.start)]
    if args.duration is not None:
        command += ['-t', str(args.duration)]
    command += ['-i', str(args.video)]
    command += ['-map', '0:v:0', '-an', '-vf', ','.join(filters), '-fps_mode', 'passthrough',
                '-q:v', '2', '-start_number', '0', str(frames / '%08d.jpg')]
    write_json(output / 'frames-command.json', command)
    run(command, output / 'frames.log')
    count = 0
    with (output / 'frames.jsonl').open('w') as stream:
        for frame in frame_records(output / 'frames.log', frames, args.start):
            stream.write(json.dumps(frame) + '\n')
            count += 1
    if not count or sum(1 for _ in frames.glob('*.jpg')) != count:
        raise ValueError('missing frames or timestamp records; inspect frames.log')
    return count


def vision_ocr(args, output):
    binary = ROOT / 'bin/ocr'
    source = ROOT / 'ocr.swift'
    if not binary.exists() or binary.stat().st_mtime < source.stat().st_mtime:
        binary.parent.mkdir(exist_ok=True)
        temporary = binary.with_suffix('.building')
        run([require('swiftc'), '-O', str(source), '-o', str(temporary)], output / 'ocr-build.log')
        temporary.replace(binary)
    # Files are streamed through stdin/stdout: a long recording need not fit in memory.
    with (output / 'frames.jsonl').open() as frames, (output / 'ocr.jsonl').open('w') as results, \
            (output / 'ocr.log').open('w') as log:
        subprocess.run([str(binary), args.ocr_language], stdin=frames, stdout=results, stderr=log, check=True)
    return validate_ocr_records(output)


def validate_ocr_records(output):
    count = 0
    for frame, result in zip(json_lines(output / 'frames.jsonl'), json_lines(output / 'ocr.jsonl'), strict=True):
        if result.get('error') or result['path'] != frame['path'] or result['timestamp'] != frame['timestamp']:
            raise ValueError(f'OCR failed or lost frame alignment: {result}')
        count += 1
    return count


def rapid_ocr(output):
    try:
        from rapidocr import RapidOCR
    except ImportError as error:
        raise ValueError('RapidOCR requires tools/battle-video/setup.sh and its .venv/bin/python') from error
    engine = RapidOCR()
    count = 0
    with (output / 'ocr.jsonl').open('w') as stream:
        for frame in json_lines(output / 'frames.jsonl'):
            result = engine(frame['path'])
            lines = []
            if result.boxes is not None:
                # RapidOCR returns an empty output (including img=None) for
                # text-free transition frames. Keep their timeline entries.
                if result.img is None:
                    raise ValueError(f'OCR boxes without an image: {frame["path"]}')
                height, width = result.img.shape[:2]
                for polygon, text, confidence in zip(result.boxes, result.txts, result.scores, strict=True):
                    left = max(0., float(polygon[:, 0].min()) / width)
                    top = max(0., float(polygon[:, 1].min()) / height)
                    right = min(1., float(polygon[:, 0].max()) / width)
                    bottom = min(1., float(polygon[:, 1].max()) / height)
                    lines.append(dict(text=text, confidence=float(confidence), box=[left, top, right-left, bottom-top]))
            lines.sort(key=lambda line: (round(line['box'][1], 2), line['box'][0]))
            stream.write(json.dumps(dict(path=frame['path'], timestamp=frame['timestamp'], lines=lines), ensure_ascii=False) + '\n')
            count += 1
    return count


def ocr(args, output):
    if args.ocr_backend != 'rapidocr':
        try:
            return dict(status='complete', frames=vision_ocr(args, output), backend='vision')
        except (ValueError, OSError, subprocess.CalledProcessError) as error:
            if args.ocr_backend == 'vision':
                raise
            fallback = str(error)
            # Keep the failed evidence when retrying with a different recognizer.
            if (output / 'ocr.jsonl').exists():
                (output / 'ocr.jsonl').rename(output / 'ocr-vision-failed.jsonl')
            print('Vision OCR unavailable; retrying with local RapidOCR', flush=True)
    else:
        fallback = None
    # OpenCV and PyAV bundle conflicting macOS media classes. Keep the OCR
    # runtime in a child process so speech can load PyAV safely afterwards.
    command = [sys.executable, str(Path(__file__).resolve()), '_ocr-worker', str(output.resolve())]
    write_json(output / 'ocr-rapid-command.json', command)
    run(command, output / 'ocr-rapid.log')
    count = validate_ocr_records(output)
    return dict(status='complete', frames=count, backend='rapidocr', fallbackReason=fallback,
                languageNote='Bundled RapidOCR model languages; ocr-language applies only to Vision.')


def speech_segments(audio, args):
    import numpy as np
    from faster_whisper import WhisperModel
    model = WhisperModel(args.model, device='cpu', compute_type='int8', cpu_threads=args.threads,
                         download_root=str(args.model_cache.resolve()))
    # FFmpeg already produced canonical PCM. Avoid a second decoder and keep
    # compatibility when PyAV changes its container-opening API.
    with wave.open(str(audio), 'rb') as source:
        if (source.getnchannels(), source.getframerate(), source.getsampwidth()) != (1, 16000, 2):
            raise ValueError('transcription requires mono 16 kHz PCM16 audio')
        samples = np.frombuffer(source.readframes(source.getnframes()), dtype='<i2').astype(np.float32) / 32768
    segments, info = model.transcribe(samples, language=None if args.language == 'auto' else args.language,
        beam_size=5, word_timestamps=True, vad_filter=True, condition_on_previous_text=False)
    return segments, info


def absolute_segment(segment, offset):
    return dict(start=offset + segment.start, end=offset + segment.end, text=segment.text.strip(),
        avgLogProbability=segment.avg_logprob, noSpeechProbability=segment.no_speech_prob,
        words=[dict(start=offset + w.start, end=offset + w.end, text=w.word, probability=w.probability)
               for w in (segment.words or [])])


def transcribe(args, output, probe):
    if not any(stream['codec_type'] == 'audio' for stream in probe['streams']):
        return dict(status='no-audio', segments=0)
    audio = output / 'audio.wav'
    command = [require('ffmpeg'), '-hide_banner', '-nostdin', '-n', '-ss', str(args.start), '-i', str(args.video)]
    if args.duration is not None:
        command += ['-t', str(args.duration)]
    command += ['-map', '0:a:0', '-vn', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', str(audio)]
    write_json(output / 'audio-command.json', command)
    run(command, output / 'audio.log')
    segments, info = speech_segments(audio, args)
    count = 0
    with (output / 'transcript.jsonl').open('w') as records, (output / 'transcript.txt').open('w') as text:
        for segment in segments:
            record = absolute_segment(segment, args.start)
            records.write(json.dumps(record, ensure_ascii=False) + '\n')
            text.write(f"[{record['start']:.3f}–{record['end']:.3f}] {record['text']}\n")
            count += 1
    return dict(status='complete', segments=count, language=info.language,
                languageProbability=info.language_probability, backend='faster-whisper', model=args.model)


def analyze(args):
    args.video = args.video.resolve(strict=True)
    require('ffmpeg')
    require('ffprobe')
    if args.transcribe and importlib.util.find_spec('faster_whisper') is None:
        raise ValueError('Speech requires faster-whisper. Run tools/battle-video/setup.sh, then use its .venv/bin/python.')
    probe = json.loads(run([require('ffprobe'), '-v', 'error', '-show_format', '-show_streams', '-of', 'json', args.video]))
    video = next((s for s in probe['streams'] if s['codec_type'] == 'video'), None)
    if not video:
        raise ValueError('input contains no video stream')
    if args.crop:
        x, y, width, height = args.crop
        # ffmpeg autorotates frames; dimensions here must describe the displayed orientation.
        rotation = next((s.get('rotation', 0) for s in video.get('side_data_list', []) if 'rotation' in s), 0)
        vw, vh = video['width'], video['height']
        if abs(rotation) % 180 == 90:
            vw, vh = vh, vw
        if x + width > vw or y + height > vh:
            raise ValueError('crop is outside the displayed video dimensions')
    args.output.mkdir(parents=True, exist_ok=False)
    manifest = dict(schemaVersion=1, status='running', video=str(args.video), sourceSHA256=digest(args.video),
        start=args.start, duration=args.duration, sampling='every-frame' if args.every_frame else 'sampled',
        requestedFPS=None if args.every_frame else args.fps, crop=args.crop,
        ocrLanguage=args.ocr_language, requestedOCRBackend=args.ocr_backend, speechRequested=args.transcribe,
        timestampConvention='Seconds relative to original media start; decoded frame PTS, not a battle clock.',
        boxConvention='Normalized [x,y,width,height], top-left origin, relative to saved (possibly cropped) frame.',
        reviewStatus='unreviewed', trainingEligible=False,
        tools={name:run([require(name), '-version']).splitlines()[0] for name in ['ffmpeg', 'ffprobe']})
    write_json(args.output / 'probe.json', probe)
    metadata = args.metadata or args.video.with_name('source.info.json')
    if metadata.is_file():
        manifest['sourceMetadata'] = json.loads(metadata.read_text())
    write_json(args.output / 'manifest.json', manifest)
    try:
        manifest['frames'] = extract_frames(args, args.output)
        print(f"Extracted {manifest['frames']} timestamped frames", flush=True)
        manifest['ocr'] = dict(status='skipped') if args.skip_ocr else ocr(args, args.output)
        write_json(args.output / 'manifest.json', manifest)
        manifest['speech'] = transcribe(args, args.output, probe) if args.transcribe else dict(status='skipped')
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        write_json(args.output / 'manifest.json', manifest)
    print(f'Analysis complete: {args.output}')


def positive_int(value):
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError('must be positive')
    return number


def finite_number(value):
    number = float(value)
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError('must be finite and nonnegative')
    return number


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '_ocr-worker':
        rapid_ocr(Path(sys.argv[2]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    listing = sub.add_parser('catalog', help='list candidate videos without downloading media')
    listing.add_argument('--channel', action='append', required=True)
    listing.add_argument('--limit', type=positive_int, default=10)
    listing.add_argument('--output', type=Path, required=True)
    listing.set_defaults(function=catalog)
    screening = sub.add_parser('screen', help='triage a catalog and optionally check analyzed footage for battle text')
    screening.add_argument('--catalog', type=Path, required=True)
    screening.add_argument('--analysis', type=Path, action='append', default=[], help='analysis directory; repeat for clips')
    screening.add_argument('--output', type=Path, required=True)
    from classify_videos import screen_catalog
    screening.set_defaults(function=screen_catalog)
    fetch = sub.add_parser('download', help='download supplied video/channel URLs, metadata and available captions')
    fetch.add_argument('url', nargs='+')
    fetch.add_argument('--limit', type=positive_int, default=3, help='maximum entries per supplied URL')
    fetch.add_argument('--max-height', type=positive_int, default=1080)
    fetch.add_argument('--sub-languages', default='en.*')
    authentication = fetch.add_mutually_exclusive_group()
    authentication.add_argument('--cookies', type=Path, help='optional user-supplied Netscape-format cookies file')
    authentication.add_argument('--cookies-from-browser', help='explicitly reuse a signed-in browser session, e.g. chrome or firefox')
    fetch.add_argument('--output', type=Path, required=True)
    fetch.set_defaults(function=download)
    analysis = sub.add_parser('analyze', help='extract frames and run local OCR; optionally transcribe speech')
    analysis.add_argument('video', type=Path)
    analysis.add_argument('--output', type=Path, required=True, help='new directory; existing outputs are never overwritten')
    analysis.add_argument('--fps', type=finite_number, default=2)
    analysis.add_argument('--every-frame', action='store_true')
    analysis.add_argument('--start', type=finite_number, default=0)
    analysis.add_argument('--duration', type=finite_number)
    analysis.add_argument('--crop', type=crop_value)
    analysis.add_argument('--skip-ocr', action='store_true')
    analysis.add_argument('--ocr-language', default='en-US')
    analysis.add_argument('--ocr-backend', choices=['auto', 'vision', 'rapidocr'], default='auto')
    analysis.add_argument('--transcribe', action='store_true')
    analysis.add_argument('--model', default='base.en', help='faster-whisper model name or local model directory')
    analysis.add_argument('--language', default='en', help='speech language code, or auto')
    analysis.add_argument('--threads', type=positive_int, default=4)
    analysis.add_argument('--model-cache', type=Path, default=ROOT / 'data/models')
    analysis.add_argument('--metadata', type=Path, help='optional source .info.json provenance')
    analysis.set_defaults(function=analyze)
    args = parser.parse_args()
    if args.command == 'analyze' and (args.fps == 0 or args.duration == 0):
        parser.error('fps and duration must be positive')
    try:
        args.function(args)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'{error}\n')
    except KeyboardInterrupt:
        parser.exit(130, 'Interrupted; partial output and manifest retained.\n')


if __name__ == '__main__':
    main()
