import contextlib
from functools import partial
import http.server
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import video_pipeline as pipeline


class PipelineUnitTests(unittest.TestCase):
    def test_text_free_frame_keeps_its_timestamp(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            frame = dict(path='/fixture/blank.jpg', timestamp=12.52)
            (root/'frames.jsonl').write_text(json.dumps(frame)+'\n')
            engine = lambda path: SimpleNamespace(img=None, boxes=None)
            module = SimpleNamespace(RapidOCR=lambda: engine)
            with patch.dict('sys.modules', rapidocr=module):
                self.assertEqual(pipeline.rapid_ocr(root), 1)
            self.assertEqual(json.loads((root/'ocr.jsonl').read_text()), dict(**frame, lines=[]))

    def test_browser_session_is_used_only_when_explicitly_requested(self):
        with tempfile.TemporaryDirectory() as directory:
            args = SimpleNamespace(output=Path(directory), url=['https://example.test/video'], limit=1,
                                   max_height=1080, sub_languages='en.*', cookies_from_browser=None)
            with patch.object(pipeline, 'require', return_value='yt-dlp'), patch.object(pipeline, 'run') as run, \
                    contextlib.redirect_stdout(io.StringIO()):
                pipeline.download(args)
                self.assertNotIn('--cookies-from-browser', run.call_args.args[0])
                args.cookies_from_browser = 'chrome'
                pipeline.download(args)
                command = run.call_args.args[0]
                self.assertEqual(command[command.index('--cookies-from-browser')+1], 'chrome')
                self.assertNotIn('--cookies', command)

    def test_speech_and_word_times_use_original_media_offset(self):
        word = SimpleNamespace(start=.1, end=.4, word='shield', probability=.8)
        segment = SimpleNamespace(start=0, end=1, text=' shield ', avg_logprob=-.1,
                                  no_speech_prob=.01, words=[word])
        result = pipeline.absolute_segment(segment, 120.5)
        self.assertEqual((result['start'], result['end']), (120.5, 121.5))
        self.assertAlmostEqual(result['words'][0]['start'], 120.6)
        self.assertEqual(result['words'][0]['probability'], .8)

    def test_rejects_invalid_crop_and_nonfinite_times(self):
        for value in ['nan', 'inf', '-1']:
            with self.assertRaises(Exception):
                pipeline.finite_number(value)
        for value in ['0:0:0:4', '-1:0:10:10', 'x:y:w:h', '0:0:4']:
            with self.assertRaises(Exception):
                pipeline.crop_value(value)

    def test_frame_logs_cannot_silently_lose_output_images(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/'frames.log').write_text('[Parsed_showinfo_0] n: 0 pts: 1 pts_time:0.125 fmt:yuv420p\n')
            with self.assertRaisesRegex(ValueError, 'does not match'):
                list(pipeline.frame_records(root/'frames.log', root, 10))
            (root/'00000000.jpg').touch()
            self.assertEqual(list(pipeline.frame_records(root/'frames.log', root, 10))[0]['timestamp'], 10.125)

    def test_catalog_keeps_channel_provenance_and_does_not_download(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)/'catalog'
            args = SimpleNamespace(output=output, channel=['https://example.test/channel/videos'], limit=2)
            response = dict(channel='Player', entries=[dict(id='abc', title='Battle', url='https://example.test/watch/abc')])
            with patch.object(pipeline, 'require', return_value='yt-dlp'), \
                    patch.object(pipeline, 'run', return_value=json.dumps(response)) as run, \
                    contextlib.redirect_stdout(io.StringIO()):
                pipeline.catalog(args)
            command = run.call_args.args[0]
            self.assertIn('--skip-download', command)
            self.assertEqual(command[command.index('--playlist-end')+1], '2')
            data = json.loads((output/'catalog.json').read_text())
            self.assertEqual(data['videos'][0]['channelURL'], args.channel[0])


@unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe') and shutil.which('swiftc'), 'macOS media tools required')
class MediaIntegrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.root = Path(cls.temporary.name)
        # A generated fixture, independent of private recordings and creator footage.
        source = cls.root/'fixture.swift'
        source.write_text('''
import Foundation
import CoreGraphics
import CoreText
import ImageIO
let space = CGColorSpaceCreateDeviceRGB()
let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
    bytesPerRow: 2560, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.setFillColor(CGColor(gray: 1, alpha: 1))
context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
let attributes = [kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 40, nil),
                  kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)] as CFDictionary
let text = CFAttributedStringCreate(nil, "THUNDER PUNCH" as CFString, attributes)!
context.textPosition = CGPoint(x: 40, y: 180)
CTLineDraw(CTLineCreateWithAttributedString(text), context)
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
assert(CGImageDestinationFinalize(destination))
''')
        generated = subprocess.run(['swift', '-module-cache-path', str(cls.root/'module-cache'),
                                    str(source), str(cls.root/'fixture.png')], capture_output=True, text=True)
        if generated.returncode:
            raise RuntimeError(generated.stderr)
        cls.video = cls.root/'source.mp4'
        subprocess.run(['ffmpeg', '-v', 'error', '-loop', '1', '-framerate', '4', '-i', str(cls.root/'fixture.png'),
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=16000', '-t', '3',
            '-vf', "select='not(eq(n,2))'", '-fps_mode', 'vfr', '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
            '-c:a', 'aac', str(cls.video)], check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def args(self, name, **changes):
        values = dict(video=self.video, output=self.root/name, start=0, duration=None,
            every_frame=False, fps=2, crop=None, skip_ocr=True, ocr_language='en-US', ocr_backend='auto',
            transcribe=False, model='tiny.en', language='en', threads=2, metadata=None,
            model_cache=self.root/'models')
        values.update(changes)
        return SimpleNamespace(**values)

    def test_variable_frame_rate_preserves_decoded_timestamps(self):
        args = self.args('sampled')
        with contextlib.redirect_stdout(io.StringIO()):
            pipeline.analyze(args)
        times = [f['timestamp'] for f in pipeline.json_lines(args.output/'frames.jsonl')]
        self.assertEqual(times, [0, .75, 1.25, 1.75, 2.25, 2.75])
        data = json.loads((args.output/'manifest.json').read_text())
        self.assertFalse(data['trainingEligible'])
        with self.assertRaises(FileExistsError):
            pipeline.analyze(args)

    def test_every_frame_clip_uses_original_times_and_ocr(self):
        args = self.args('ocr-clip', start=.125, duration=1, every_frame=True, skip_ocr=False,
                         crop=(0, 0, 600, 300))
        with contextlib.redirect_stdout(io.StringIO()):
            pipeline.analyze(args)
        frames = list(pipeline.json_lines(args.output/'frames.jsonl'))
        self.assertEqual([f['timestamp'] for f in frames], [.25, .75, 1])
        results = list(pipeline.json_lines(args.output/'ocr.jsonl'))
        self.assertEqual(len(results), len(frames))
        self.assertTrue(any('THUNDER' in line['text'] for r in results for line in r['lines']))
        self.assertTrue(all(0 <= v <= 1 for r in results for line in r['lines'] for v in line['box']))

    def test_transcription_audio_and_offset_with_injected_decoder(self):
        args = self.args('speech', start=.5, duration=1, transcribe=True)
        segment = SimpleNamespace(start=.1, end=.8, text='Shield now', avg_logprob=-.1,
                                  no_speech_prob=.01, words=[])
        info = SimpleNamespace(language='en', language_probability=.99)
        with patch.object(pipeline, 'speech_segments', return_value=(iter([segment]), info)), \
                patch.object(pipeline.importlib.util, 'find_spec', return_value=True), \
                contextlib.redirect_stdout(io.StringIO()):
            pipeline.analyze(args)
        result = list(pipeline.json_lines(args.output/'transcript.jsonl'))[0]
        self.assertEqual((result['start'], result['end']), (.6, 1.3))
        self.assertTrue((args.output/'audio.wav').is_file())

    @unittest.skipUnless(shutil.which('yt-dlp'), 'yt-dlp required')
    def test_downloads_generated_video_from_local_server_and_archives_it(self):
        class QuietHandler(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), partial(QuietHandler, directory=str(self.root)))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        args = SimpleNamespace(output=self.root/'downloads', url=[f'http://127.0.0.1:{server.server_port}/source.mp4'],
                               limit=1, max_height=1080, sub_languages='en.*')
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                pipeline.download(args)
                pipeline.download(args)
            videos = list(args.output.glob('*/source.mp4'))
            self.assertEqual(len(videos), 1)
            self.assertEqual(pipeline.digest(videos[0]), pipeline.digest(self.video))
            self.assertEqual(len(list(args.output.glob('*/source.info.json'))), 1)
            self.assertEqual(len((args.output/'archive.txt').read_text().splitlines()), 1)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()


if __name__ == '__main__':
    unittest.main()
