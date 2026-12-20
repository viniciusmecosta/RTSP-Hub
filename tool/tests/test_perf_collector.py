import contextlib
import io
import json
import sys
import threading
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'perf'))
import collector
from perf_schema import SAMPLE_FIELDS, ensure_external_directory, normalize_sample

def stat_line(pid, ppid, utime, threads=1, rss=100, comm='app', stime=0):
    fields = ['0'] * 49
    fields[0] = 'S'
    fields[1] = str(ppid)
    fields[11] = str(utime)
    fields[12] = str(stime)
    fields[17] = str(threads)
    fields[21] = str(rss)
    return f'{pid} ({comm}) ' + ' '.join(fields)


def stat(pid, ppid, ticks, threads=1, rss=256):
    return collector.ProcessStat(pid, ppid, ticks, threads, rss)


def base_config(**overrides):
    config = {
        'scenario': 'B0', 'variant': 'base', 'sha': 'abc1234', 'flags': ['legacy'],
        'platform': 'linux', 'machine': 'mtest', 'decoder': 'sw', 'renderer': 'gl',
        'input_w': 1280, 'input_h': 720, 'profile': 'release', 'fps_nominal': 15.0,
        'quality': 'sd', 'round': 1, 'interval_s': 1.0, 'duration_s': 3.0, 'session_feed': None,
    }
    config.update(overrides)
    return config


class FakeClock:
    def __init__(self):
        self.now = 1000.0

    def monotonic(self):
        return self.now

    def wall(self):
        return 1700000000.0 + self.now

    def sleep(self, seconds):
        self.now += seconds


class ParseStatTest(unittest.TestCase):
    def test_comm_with_spaces_and_parentheses_does_not_shift_fields(self):
        parsed = collector.parse_stat(stat_line(42, 7, 150, threads=9, rss=321, comm='my (odd) app'))
        self.assertEqual(parsed, collector.ProcessStat(42, 7, 150, 9, 321))

    def test_user_and_system_ticks_are_added(self):
        self.assertEqual(collector.parse_stat(stat_line(5, 1, 30, stime=12)).cpu_ticks, 42)

    def test_malformed_text_is_rejected(self):
        with self.assertRaises(ValueError):
            collector.parse_stat('garbage')

    def test_process_table_skips_unreadable_and_non_numeric_entries(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            (root / '10').mkdir()
            (root / '10' / 'stat').write_text(stat_line(10, 1, 5), encoding='utf-8')
            (root / '11').mkdir()
            (root / '12').mkdir()
            (root / '12' / 'stat').write_text('broken', encoding='utf-8')
            (root / 'self').mkdir()
            table = collector.read_process_table(root)
        self.assertEqual(set(table), {10})

    def test_live_table_contains_the_current_process(self):
        import os
        self.assertIn(os.getpid(), collector.read_process_table())


class CpuFormulaTest(unittest.TestCase):
    def test_normalization_follows_the_v3_formula(self):
        self.assertAlmostEqual(collector.normalized_cpu_pct(2.0, 1.0, 4), 50.0)
        self.assertAlmostEqual(collector.normalized_cpu_pct(0.5, 2.0, 2), 12.5)

    def test_zero_cpu_is_zero_not_missing(self):
        self.assertEqual(collector.normalized_cpu_pct(0.0, 1.0, 4), 0.0)

    def test_invalid_window_is_missing(self):
        self.assertIsNone(collector.normalized_cpu_pct(1.0, 0.0, 4))
        self.assertIsNone(collector.normalized_cpu_pct(1.0, 1.0, 0))


class SamplerTest(unittest.TestCase):
    def sampler(self):
        return collector.ProcessTreeSampler(1, logical_cpus=4, ticks_per_second=100, page_size=4096)

    def test_first_sample_has_no_cpu_and_tree_is_summed(self):
        table = {1: stat(1, 0, 0, 3), 2: stat(2, 1, 0, 2), 3: stat(3, 2, 0, 1), 9: stat(9, 8, 0, 50)}
        reading = self.sampler().sample(table, 0.0)
        self.assertIsNone(reading['cpu_pct'])
        self.assertEqual(reading['threads'], 6)
        self.assertEqual(reading['processes'], 3)
        self.assertAlmostEqual(reading['rss_mib'], 3 * 256 * 4096 / 1048576)

    def test_children_cpu_is_included_and_zero_delta_is_zero(self):
        sampler = self.sampler()
        sampler.sample({1: stat(1, 0, 0), 2: stat(2, 1, 0)}, 0.0)
        busy = sampler.sample({1: stat(1, 0, 100), 2: stat(2, 1, 100)}, 1.0)
        idle = sampler.sample({1: stat(1, 0, 100), 2: stat(2, 1, 100)}, 2.0)
        self.assertAlmostEqual(busy['cpu_pct'], 50.0)
        self.assertEqual(idle['cpu_pct'], 0.0)

    def test_exited_child_and_reused_pid_never_produce_negative_cpu(self):
        sampler = self.sampler()
        sampler.sample({1: stat(1, 0, 500), 2: stat(2, 1, 900)}, 0.0)
        reading = sampler.sample({1: stat(1, 0, 600), 2: stat(2, 1, 10)}, 1.0)
        self.assertAlmostEqual(reading['cpu_pct'], 100 * (1.0 + 0.0) / 4)

    def test_new_child_counts_its_ticks(self):
        sampler = self.sampler()
        sampler.sample({1: stat(1, 0, 0)}, 0.0)
        reading = sampler.sample({1: stat(1, 0, 0), 4: stat(4, 1, 20)}, 1.0)
        self.assertAlmostEqual(reading['cpu_pct'], 100 * 0.2 / 4)

    def test_missing_root_ends_sampling(self):
        self.assertIsNone(self.sampler().sample({2: stat(2, 1, 0)}, 0.0))


class SchemaTest(unittest.TestCase):
    def test_absent_fields_become_null_and_unknown_fields_are_dropped(self):
        sample = normalize_sample({'t_ms': 5, 'url': 'rtsp://x', 'cpu_pct': 1.5})
        self.assertEqual(tuple(sample), SAMPLE_FIELDS)
        self.assertIsNone(sample['rss_mib'])
        self.assertEqual(sample['cpu_pct'], 1.5)
        self.assertEqual(sample['scope'], 'process')

    def test_addresses_urls_and_bad_types_are_not_kept(self):
        sample = normalize_sample({
            't_ms': 1, 'session_id': 'rtsp://user:pw@host/cam', 'decoder': '192.168.1.20',
            'generation': 1.5, 'cpu_pct': float('nan'), 'drops_decode': True, 'active': 'yes', 'renderer': 'gl',
        })
        self.assertIsNone(sample['session_id'])
        self.assertIsNone(sample['decoder'])
        self.assertIsNone(sample['generation'])
        self.assertIsNone(sample['cpu_pct'])
        self.assertIsNone(sample['drops_decode'])
        self.assertIsNone(sample['active'])
        self.assertEqual(sample['renderer'], 'gl')

    def test_sample_without_timestamp_is_rejected(self):
        self.assertIsNone(normalize_sample({'cpu_pct': 1}))
        self.assertIsNone(normalize_sample('x'))

    def test_session_identity_selects_session_scope(self):
        self.assertEqual(normalize_sample({'t_ms': 0, 'session_id': 's1'})['scope'], 'session')

    def test_output_directory_inside_the_repository_is_refused(self):
        with self.assertRaises(ValueError):
            ensure_external_directory(Path(__file__).resolve().parent)
        with TemporaryDirectory() as directory:
            self.assertEqual(ensure_external_directory(Path(directory) / 'novo'), (Path(directory) / 'novo').resolve())


class CollectTest(unittest.TestCase):
    def run_collect(self, config, tables, feed_text=None, stop=None):
        clock = FakeClock()
        sequence = iter(tables)
        last = {}

        def read_table():
            nonlocal last
            last = next(sequence, last)
            return last

        with TemporaryDirectory() as directory:
            output = Path(directory)
            if feed_text is not None:
                (output / 'feed.jsonl').write_text(feed_text, encoding='utf-8')
                config = {**config, 'session_feed': str(output / 'feed.jsonl')}
            manifest = collector.collect(
                config, output, 1, stop or threading.Event(), read_table=read_table, monotonic=clock.monotonic,
                wall=clock.wall, sleep=clock.sleep, logical_cpus=4, ticks_per_second=100, page_size=4096,
            )
            lines = (output / 'series.jsonl').read_text(encoding='utf-8').splitlines()
            stored = json.loads((output / 'manifest.json').read_text(encoding='utf-8'))
        return manifest, stored, [json.loads(line) for line in lines]

    def tables(self, count):
        return [{1: stat(1, 0, 100 * index), 2: stat(2, 1, 50 * index)} for index in range(count)]

    def test_series_is_one_hertz_with_all_fields_and_manifest_is_sanitized(self):
        manifest, stored, records = self.run_collect(base_config(), self.tables(10))
        self.assertEqual([record['t_ms'] for record in records], [0, 1000, 2000, 3000])
        self.assertTrue(all(tuple(record) == SAMPLE_FIELDS for record in records))
        self.assertTrue(all(record['scope'] == 'process' and record['session_id'] is None for record in records))
        self.assertIsNone(records[0]['cpu_pct'])
        self.assertAlmostEqual(records[1]['cpu_pct'], 100 * 1.5 / 4)
        self.assertEqual(stored, manifest)
        self.assertEqual(stored['stop_reason'], 'duration')
        self.assertEqual(stored['samples'], 4)
        self.assertEqual(stored['logical_cpus'], 4)
        self.assertNotIn('session_feed', stored)
        self.assertNotIn('pid', stored)

    def test_target_exit_stops_the_series_and_is_recorded(self):
        manifest, _, records = self.run_collect(base_config(duration_s=0.0), self.tables(2) + [{}])
        self.assertEqual(manifest['stop_reason'], 'target_exited')
        self.assertEqual(len(records), 2)

    def test_interrupt_is_recorded(self):
        stop = threading.Event()
        stop.set()
        manifest, _, records = self.run_collect(base_config(), self.tables(3), stop=stop)
        self.assertEqual(manifest['stop_reason'], 'interrupted')
        self.assertEqual(records, [])

    def test_session_feed_is_merged_separately_from_process_samples(self):
        feed = '\n'.join([
            json.dumps({'session_id': 's1', 'generation': 1, 'queue_ms': 4.0, 'drops_decode': 0, 'url': 'rtsp://x'}),
            'not json',
            json.dumps({'session_id': 's1', 'generation': 2, 'fps_presented': 14.5}),
        ]) + '\n' + json.dumps({'session_id': 's1', 'generation': 3})
        _, _, records = self.run_collect(base_config(duration_s=0.0), self.tables(1) + [{}], feed_text=feed)
        sessions = [record for record in records if record['scope'] == 'session']
        self.assertEqual([record['generation'] for record in sessions], [1, 2])
        self.assertIsNone(sessions[0]['cpu_pct'])
        self.assertEqual(sessions[0]['queue_ms'], 4.0)
        self.assertEqual(sessions[0]['variant'], 'base')
        self.assertIsNone(sessions[1]['queue_ms'])

    def test_existing_series_is_not_overwritten(self):
        with TemporaryDirectory() as directory:
            (Path(directory) / 'series.jsonl').write_text('x', encoding='utf-8')
            with self.assertRaises(FileExistsError):
                collector.collect(base_config(), Path(directory), 1, threading.Event())
            self.assertEqual((Path(directory) / 'series.jsonl').read_text(encoding='utf-8'), 'x')


class ArgumentsTest(unittest.TestCase):
    def parse(self, *extra):
        return collector.config_from_arguments(collector.parse_arguments(
            ['--out', '/tmp/x', '--pid', '1', '--scenario', 'B0', '--variant', 'base', *extra]))

    def test_defaults_use_a_hashed_machine_label(self):
        config = self.parse()
        self.assertRegex(config['machine'], r'^m[0-9a-f]{12}$')
        self.assertEqual(config['platform'], 'linux')

    def test_flags_and_labels_must_be_plain_tokens(self):
        with self.assertRaises(ValueError):
            self.parse('--flag', 'rtsp://10.0.0.5/cam')
        with self.assertRaises(ValueError):
            self.parse('--machine', '10.0.0.5')

    def test_output_inside_repository_returns_error_code(self):
        repository_path = Path(__file__).resolve().parent / 'saida'
        with contextlib.redirect_stderr(io.StringIO()):
            status = collector.main(['--out', str(repository_path), '--pid', '1', '--scenario', 'B0', '--variant', 'base'])
        self.assertEqual(status, 2)
        self.assertFalse(repository_path.exists())

    def test_output_directory_is_mandatory(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            collector.parse_arguments(['--pid', '1', '--scenario', 'B0', '--variant', 'base'])


if __name__ == '__main__':
    unittest.main()
