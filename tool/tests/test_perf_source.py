import contextlib
import io
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'perf'))
import lab_source
from lab_source import SourceConfig


class BuildCommandTest(unittest.TestCase):
    def option(self, command, name):
        return command[command.index(name) + 1]

    def test_cadence_codec_and_gop_are_fixed(self):
        command = lab_source.build_command(SourceConfig(fps=15, gop_seconds=2))
        self.assertEqual(self.option(command, '-c:v'), 'libx264')
        self.assertEqual(self.option(command, '-g'), '30')
        self.assertEqual(self.option(command, '-keyint_min'), '30')
        self.assertEqual(self.option(command, '-sc_threshold'), '0')
        self.assertEqual(self.option(command, '-bf'), '0')
        self.assertEqual(self.option(command, '-r'), '15')
        self.assertIn('-re', command)
        self.assertIn('-an', command)

    def test_source_is_testsrc2_with_visible_counter_and_clock(self):
        command = lab_source.build_command(SourceConfig(width=640, height=360, fps=10))
        graph = self.option(command, '-i')
        self.assertIn('testsrc2=size=640x360:rate=10', graph)
        self.assertIn('%{frame_num}', graph)
        self.assertIn('%{pts', graph)

    def test_rtsp_target_uses_tcp_and_duration_is_optional(self):
        command = lab_source.build_command(SourceConfig(url='rtsp://127.0.0.1:9000/x', duration_s=20))
        self.assertEqual(command[-1], 'rtsp://127.0.0.1:9000/x')
        self.assertEqual(self.option(command, '-rtsp_transport'), 'tcp')
        self.assertEqual(self.option(command, '-t'), '20')
        self.assertNotIn('-t', lab_source.build_command(SourceConfig()))

    def test_file_output_replaces_the_rtsp_target(self):
        command = lab_source.build_command(SourceConfig(), output_file='/tmp/a.mp4')
        self.assertEqual(command[-2:], ['-y', '/tmp/a.mp4'])
        self.assertNotIn('rtsp', command)

    def test_invalid_geometry_and_cadence_are_rejected(self):
        for config in (SourceConfig(width=641), SourceConfig(height=0), SourceConfig(fps=0), SourceConfig(duration_s=-1)):
            with self.subTest(config=config), self.assertRaises(ValueError):
                lab_source.build_command(config)

    def test_urls_with_credentials_or_other_schemes_are_rejected(self):
        for url in ('rtsp://user:secret@host/x', 'http://host/x', 'rtsp:///x'):
            with self.subTest(url=url), self.assertRaises(ValueError):
                lab_source.validate_url(url)
        self.assertEqual(lab_source.validate_url('rtsp://127.0.0.1:8554/lab'), 'rtsp://127.0.0.1:8554/lab')


class MainTest(unittest.TestCase):
    def test_print_command_does_not_start_ffmpeg(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = lab_source.main(['--print-command', '--ffmpeg', 'ffmpeg-ausente', '--fps', '25', '--gop-seconds', '1'])
        self.assertEqual(status, 0)
        self.assertTrue(output.getvalue().startswith('ffmpeg-ausente '))
        self.assertIn('-g 25 ', output.getvalue())

    def test_file_inside_the_repository_is_refused(self):
        with contextlib.redirect_stderr(io.StringIO()):
            status = lab_source.main(['--print-command', '--file', str(Path(__file__).resolve().parent / 'saida' / 'a.mp4')])
        self.assertEqual(status, 2)
        self.assertFalse((Path(__file__).resolve().parent / 'saida').exists())

    def test_file_outside_the_repository_creates_only_its_directory(self):
        with TemporaryDirectory() as directory:
            target = Path(directory) / 'lab' / 'a.mp4'
            with contextlib.redirect_stdout(io.StringIO()):
                status = lab_source.main(['--print-command', '--file', str(target)])
            self.assertEqual(status, 0)
            self.assertTrue(target.parent.is_dir())
            self.assertFalse(target.exists())


if __name__ == '__main__':
    unittest.main()
