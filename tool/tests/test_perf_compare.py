import contextlib
import io
import json
import random
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'perf'))
import comparator
from perf_schema import SAMPLE_FIELDS

MANIFEST = {
    'scenario': 'B1', 'platform': 'linux', 'machine': 'mtest', 'decoder': 'sw',
    'input_w': 1280, 'input_h': 720, 'profile': 'release', 'fps_nominal': 15.0,
    'variant': 'base', 'sha': 'aaa1111',
}


def process(t, cpu=None, rss=None, threads=None):
    return {'t_ms': t * 1000, 'scope': 'process', 'cpu_pct': cpu, 'rss_mib': rss, 'threads': threads}


def session(t, generation=1, sid='s1', **fields):
    return {'t_ms': t * 1000, 'scope': 'session', 'session_id': sid, 'generation': generation, **fields}


class RunFixture:
    def __init__(self):
        self.directories = []

    def make(self, samples, **manifest):
        import tempfile
        directory = tempfile.mkdtemp()
        self.directories.append(directory)
        (Path(directory) / 'manifest.json').write_text(json.dumps({**MANIFEST, **manifest}), encoding='utf-8')
        lines = [sample if isinstance(sample, str) else json.dumps(sample) for sample in samples]
        (Path(directory) / 'series.jsonl').write_text('\n'.join(lines) + '\n', encoding='utf-8')
        return directory

    def cleanup(self):
        import shutil
        for directory in self.directories:
            shutil.rmtree(directory, ignore_errors=True)


class ComparatorTestCase(unittest.TestCase):
    def setUp(self):
        self.fixture = RunFixture()
        self.addCleanup(self.fixture.cleanup)

    def run_of(self, samples, warmup=0.0, **manifest):
        return comparator.load_run(self.fixture.make(samples, **manifest), warmup)

    def series(self, cpu, rss=200.0, count=5):
        return [process(t, cpu, rss, 10) for t in range(count)]


class SummaryTest(ComparatorTestCase):
    def test_absent_fields_stay_null_and_do_not_become_zero(self):
        run = self.run_of([process(0, cpu=10.0), process(1, cpu=20.0)])
        metrics = run['summary']['metrics']
        self.assertEqual(metrics['cpu_pct']['mean'], 15.0)
        self.assertIsNone(metrics['rss_mib'])
        self.assertIsNone(metrics['queue_ms'])
        self.assertEqual(run['summary']['counters'], {'drops_decode': None, 'drops_render': None, 'reconnects': None})

    def test_zero_values_are_real_measurements(self):
        run = self.run_of([process(0, cpu=0.0, rss=0.0), process(1, cpu=0.0, rss=0.0)])
        self.assertEqual(run['summary']['metrics']['cpu_pct']['mean'], 0.0)
        self.assertEqual(run['summary']['metrics']['cpu_pct']['n'], 2)

    def test_percentiles_use_interpolation(self):
        run = self.run_of([process(t, cpu=float(t + 1)) for t in range(10)])
        cpu = run['summary']['metrics']['cpu_pct']
        self.assertAlmostEqual(cpu['p50'], 5.5)
        self.assertAlmostEqual(cpu['p95'], 9.55)
        self.assertEqual(cpu['max'], 10.0)

    def test_warmup_window_is_excluded(self):
        run = self.run_of([process(0, cpu=90.0), process(1, cpu=90.0), process(2, cpu=10.0), process(3, cpu=10.0)], warmup=2.0)
        self.assertEqual(run['summary']['metrics']['cpu_pct']['mean'], 10.0)

    def test_process_cost_is_not_summed_over_sessions(self):
        run = self.run_of([
            process(0, cpu=10.0), process(1, cpu=10.0),
            session(0, sid='a', cpu_pct=99.0, queue_ms=5.0), session(0, sid='b', cpu_pct=99.0, queue_ms=7.0),
        ])
        self.assertEqual(run['summary']['metrics']['cpu_pct']['mean'], 10.0)
        self.assertEqual(run['summary']['metrics']['queue_ms']['mean'], 6.0)
        self.assertEqual(run['summary']['sessions'], 2)


class CounterTest(ComparatorTestCase):
    def test_reopening_restarts_counters_with_a_new_generation(self):
        run = self.run_of([
            session(0, 1, drops_decode=0, reconnects=0), session(1, 1, drops_decode=5, reconnects=1),
            session(2, 1, drops_decode=10, reconnects=1),
            session(3, 2, drops_decode=0, reconnects=0), session(4, 2, drops_decode=2, reconnects=0),
            session(5, 2, drops_decode=3, reconnects=1),
        ])
        summary = run['summary']
        self.assertEqual(summary['counters']['drops_decode'], 20)
        self.assertEqual(summary['counters']['reconnects'], 2)
        self.assertEqual(summary['reopens'], 1)
        self.assertGreaterEqual(summary['counter_resets'], 1)

    def test_counter_going_backwards_inside_a_generation_is_a_reset(self):
        run = self.run_of([session(0, 1, reconnects=10), session(1, 1, reconnects=14), session(2, 1, reconnects=1), session(3, 1, reconnects=3)])
        self.assertEqual(run['summary']['counters']['reconnects'], 6)
        self.assertEqual(run['summary']['counter_resets'], 1)

    def test_sessions_are_accumulated_independently(self):
        run = self.run_of([
            session(0, 1, 'a', drops_decode=1, reconnects=0), session(1, 1, 'a', drops_decode=4, reconnects=2),
            session(0, 1, 'b', drops_decode=2, reconnects=100), session(1, 1, 'b', drops_decode=3, reconnects=101),
        ])
        self.assertEqual(run['summary']['counters']['drops_decode'], 10)
        self.assertEqual(run['summary']['counters']['reconnects'], 3)

    def test_single_sample_generation_contributes_nothing(self):
        run = self.run_of([session(0, 1, reconnects=7)])
        self.assertEqual(run['summary']['counters']['reconnects'], 0)

    def test_null_counter_is_unknown_not_zero(self):
        run = self.run_of([session(0, 1, queue_ms=3.0), session(1, 1, queue_ms=4.0)])
        self.assertIsNone(run['summary']['counters']['drops_decode'])

    def test_window_deltas_are_summed_without_redifferencing(self):
        run = self.run_of([
            session(0, 1, drops_decode=1, drops_render=1),
            session(1, 1, drops_decode=1, drops_render=1),
            session(2, 1, drops_decode=1, drops_render=1),
        ])
        self.assertEqual(run['summary']['counters']['drops_decode'], 3)
        self.assertEqual(run['summary']['counters']['drops_render'], 3)

    def test_window_deltas_across_generation_switch_are_all_counted(self):
        run = self.run_of([
            session(0, 1, drops_decode=1, drops_render=0, reconnects=0),
            session(1, 1, drops_decode=2, drops_render=1, reconnects=1),
            session(2, 2, drops_decode=3, drops_render=2, reconnects=0),
            session(3, 2, drops_decode=1, drops_render=1, reconnects=2),
        ])
        summary = run['summary']
        self.assertEqual(summary['counters']['drops_decode'], 7)
        self.assertEqual(summary['counters']['drops_render'], 4)
        self.assertEqual(summary['counters']['reconnects'], 3)
        self.assertEqual(summary['reopens'], 1)

    def test_negative_window_delta_is_ignored_and_counted_as_reset(self):
        run = self.run_of([
            session(0, 1, drops_decode=2),
            session(1, 1, drops_decode=-1),
            session(2, 1, drops_decode=3),
        ])
        self.assertEqual(run['summary']['counters']['drops_decode'], 5)
        self.assertEqual(run['summary']['counter_resets'], 1)

    def test_session_metrics_jsonl_to_comparator_summary(self):
        raw_lines = [
            {'kind': 'session', 't_ms': 0, 'session_id': 1, 'generation': 1, 'active': True,
             'input_w': 640, 'input_h': 360, 'decoder': 'vaapi', 'queue_ms': 10,
             'drops_decode': 'unknown', 'drops_render': 'unknown', 'reconnects': 0},
            {'kind': 'session', 't_ms': 1000, 'session_id': 1, 'generation': 1, 'active': True,
             'input_w': 640, 'input_h': 360, 'decoder': 'vaapi', 'queue_ms': 12,
             'drops_decode': 1, 'drops_render': 1, 'reconnects': 0},
            {'kind': 'session', 't_ms': 2000, 'session_id': 1, 'generation': 1, 'active': True,
             'input_w': 640, 'input_h': 360, 'decoder': 'vaapi', 'queue_ms': 11,
             'drops_decode': 1, 'drops_render': 1, 'reconnects': 1},
            {'kind': 'session', 't_ms': 3000, 'session_id': 1, 'generation': 2, 'active': True,
             'input_w': 640, 'input_h': 360, 'decoder': 'vaapi', 'queue_ms': 15,
             'drops_decode': 'unknown', 'drops_render': 'unknown', 'reconnects': 0},
            {'kind': 'session', 't_ms': 4000, 'session_id': 1, 'generation': 2, 'active': True,
             'input_w': 640, 'input_h': 360, 'decoder': 'vaapi', 'queue_ms': 9,
             'drops_decode': 1, 'drops_render': 1, 'reconnects': 0},
        ]
        normalized = [
            {
                't_ms': row['t_ms'],
                'scope': 'session',
                'session_id': str(row['session_id']),
                'generation': row['generation'],
                'active': row['active'],
                'input_w': row['input_w'],
                'input_h': row['input_h'],
                'decoder': row['decoder'],
                'queue_ms': row['queue_ms'],
                'drops_decode': row['drops_decode'] if isinstance(row['drops_decode'], int) else None,
                'drops_render': row['drops_render'] if isinstance(row['drops_render'], int) else None,
                'reconnects': row['reconnects'],
            }
            for row in raw_lines
        ]
        run = self.run_of(normalized)
        summary = run['summary']
        self.assertEqual(summary['counters'], {'drops_decode': 3, 'drops_render': 3, 'reconnects': 1})
        self.assertEqual(summary['reopens'], 1)
        self.assertGreaterEqual(summary['counter_resets'], 1)


class DataQualityTest(ComparatorTestCase):
    def test_out_of_order_samples_give_the_same_result_as_sorted_ones(self):
        ordered = sorted(
            [session(t, 1, drops_decode=t * 2, queue_ms=float(t)) for t in range(8)] + self.series(10.0, count=8),
            key=lambda sample: sample['t_ms'],
        )
        shuffled = list(ordered)
        random.Random(7).shuffle(shuffled)
        first = self.run_of(ordered)
        second = self.run_of(shuffled)
        self.assertEqual(second['summary']['counters'], first['summary']['counters'])
        self.assertEqual(second['summary']['metrics'], first['summary']['metrics'])
        self.assertEqual(first['summary']['data_quality']['out_of_order'], 0)
        self.assertGreater(second['summary']['data_quality']['out_of_order'], 0)

    def test_repeated_samples_are_counted_once(self):
        samples = [session(0, 1, drops_decode=0), session(1, 1, drops_decode=5)]
        run = self.run_of(samples + [samples[1], samples[1]] + [process(0, cpu=10.0), process(0, cpu=10.0)])
        self.assertEqual(run['summary']['counters']['drops_decode'], 5)
        self.assertEqual(run['summary']['metrics']['cpu_pct']['n'], 1)
        self.assertEqual(run['summary']['data_quality']['duplicates'], 3)

    def test_invalid_lines_are_counted_and_skipped(self):
        run = self.run_of(['not json', '[]', '{"cpu_pct": 3}', json.dumps(process(0, cpu=4.0)), ''])
        self.assertEqual(run['summary']['data_quality']['invalid_lines'], 3)
        self.assertEqual(run['summary']['metrics']['cpu_pct']['n'], 1)

    def test_every_loaded_sample_has_the_full_schema(self):
        samples, _ = comparator.load_samples(self.fixture.make([process(0, cpu=1.0)]) + '/series.jsonl')
        self.assertEqual(tuple(samples[0]), SAMPLE_FIELDS)


class QualityChangeTest(ComparatorTestCase):
    def test_quality_switch_is_detected_and_blocks_the_relative_gain(self):
        stable = self.run_of(self.series(40.0) + [session(t, 1, quality='sd', input_w=640, input_h=360) for t in range(5)])
        switching = self.run_of(self.series(20.0) + [
            session(0, 1, quality='hd', input_w=1280, input_h=720), session(1, 1, quality='hd', input_w=1280, input_h=720),
            session(2, 1, quality='sd', input_w=640, input_h=360), session(3, 1, quality='sd', input_w=640, input_h=360),
        ])
        self.assertEqual(stable['summary']['quality_changes'], 0)
        self.assertEqual(switching['summary']['quality_changes'], 1)
        result = comparator.compare_runs([stable], [switching])
        cpu = result['costs_mean']['cpu_pct']
        self.assertTrue(result['quality_confounded'])
        self.assertIsNone(cpu['relative_gain_pct'])
        self.assertEqual(cpu['gain_unavailable_reason'], 'quality_changed')
        self.assertEqual(cpu['median_paired_difference'], -20.0)

    def test_different_fixed_qualities_between_sides_block_the_gain(self):
        base = self.run_of(self.series(40.0) + [session(t, 1, quality='hd') for t in range(5)])
        candidate = self.run_of(self.series(20.0) + [session(t, 1, quality='sd') for t in range(5)])
        result = comparator.compare_runs([base], [candidate])
        self.assertIsNone(result['costs_mean']['cpu_pct']['relative_gain_pct'])

    def test_same_quality_allows_the_gain(self):
        base = self.run_of(self.series(40.0) + [session(t, 1, quality='sd') for t in range(5)])
        candidate = self.run_of(self.series(30.0) + [session(t, 1, quality='sd') for t in range(5)])
        result = comparator.compare_runs([base], [candidate])
        self.assertFalse(result['quality_confounded'])
        self.assertAlmostEqual(result['costs_mean']['cpu_pct']['relative_gain_pct'], 25.0)


class CompatibilityTest(ComparatorTestCase):
    def test_each_incompatible_key_rejects_the_pair(self):
        changes = {
            'scenario': 'B4', 'platform': 'windows', 'machine': 'mother', 'decoder': 'hw',
            'input_w': 1920, 'input_h': 1080, 'profile': 'profile', 'fps_nominal': 30.0,
        }
        base = self.run_of(self.series(10.0))
        for key, value in changes.items():
            with self.subTest(key=key):
                other = self.run_of(self.series(5.0), **{key: value})
                with self.assertRaises(comparator.IncompatibleRuns) as raised:
                    comparator.compare_runs([base], [other])
                self.assertEqual(raised.exception.keys, (key,))

    def test_missing_manifest_field_on_one_side_is_incompatible(self):
        base = self.run_of(self.series(10.0))
        other = self.run_of(self.series(5.0), decoder=None)
        with self.assertRaises(comparator.IncompatibleRuns):
            comparator.compare_runs([base], [other])

    def test_variant_and_sha_may_differ(self):
        base = self.run_of(self.series(10.0))
        other = self.run_of(self.series(5.0), variant='cand', sha='bbb2222')
        result = comparator.compare_runs([base], [other])
        self.assertEqual(result['candidate']['variants'], ['cand'])

    def test_incompatibility_inside_one_side_is_rejected(self):
        first = self.run_of(self.series(10.0))
        second = self.run_of(self.series(10.0), machine='other')
        candidate = [self.run_of(self.series(5.0)), self.run_of(self.series(5.0))]
        with self.assertRaises(comparator.IncompatibleRuns):
            comparator.compare_runs([first, second], candidate)

    def test_unpaired_runs_are_rejected(self):
        with self.assertRaises(ValueError):
            comparator.compare_runs([self.run_of(self.series(1.0))], [])

    def test_adaptive_mismatch_rejects_the_pair(self):
        base = self.run_of(self.series(10.0), adaptive=True)
        other = self.run_of(self.series(5.0), adaptive=False)
        with self.assertRaises(comparator.IncompatibleRuns) as raised:
            comparator.compare_runs([base], [other])
        self.assertEqual(raised.exception.keys, ('adaptive',))

    def test_renderer_mismatch_rejects_the_pair(self):
        base = self.run_of(self.series(10.0), renderer='gl')
        other = self.run_of(self.series(5.0), renderer='sw')
        with self.assertRaises(comparator.IncompatibleRuns) as raised:
            comparator.compare_runs([base], [other])
        self.assertEqual(raised.exception.keys, ('renderer',))

    def test_effective_decoder_mismatch_rejects_the_pair(self):
        base = self.run_of(self.series(10.0), decoder='vaapi')
        other = self.run_of(self.series(5.0), decoder='no')
        with self.assertRaises(comparator.IncompatibleRuns) as raised:
            comparator.compare_runs([base], [other])
        self.assertEqual(raised.exception.keys, ('decoder',))

    def test_optional_compatibility_keys_allow_absent_on_both_sides(self):
        base = self.run_of(self.series(10.0))
        other = self.run_of(self.series(5.0))
        result = comparator.compare_runs([base], [other])
        self.assertNotIn('adaptive', result['compatibility'])
        self.assertNotIn('renderer', result['compatibility'])

    def test_optional_compatibility_key_missing_on_one_side_is_incompatible(self):
        base = self.run_of(self.series(10.0), adaptive=False)
        other = self.run_of(self.series(5.0))
        with self.assertRaises(comparator.IncompatibleRuns) as raised:
            comparator.compare_runs([base], [other])
        self.assertEqual(raised.exception.keys, ('adaptive',))

    def test_matching_optional_compatibility_keys_are_reported(self):
        base = self.run_of(self.series(10.0), adaptive=False, renderer='gl')
        other = self.run_of(self.series(5.0), adaptive=False, renderer='gl')
        result = comparator.compare_runs([base], [other])
        self.assertIs(result['compatibility']['adaptive'], False)
        self.assertEqual(result['compatibility']['renderer'], 'gl')


class StatisticsTest(ComparatorTestCase):
    def test_median_of_means_paired_differences_and_gain(self):
        base = [self.run_of(self.series(cpu, rss=rss)) for cpu, rss in ((40.0, 300.0), (50.0, 320.0), (90.0, 310.0))]
        candidate = [self.run_of(self.series(cpu, rss=rss)) for cpu, rss in ((30.0, 150.0), (35.0, 160.0), (45.0, 155.0))]
        result = comparator.compare_runs(base, candidate)
        cpu = result['costs_mean']['cpu_pct']
        self.assertEqual(cpu['base']['median'], 50.0)
        self.assertEqual(cpu['candidate']['median'], 35.0)
        self.assertEqual(cpu['paired_differences'], [-10.0, -15.0, -45.0])
        self.assertEqual(cpu['median_paired_difference'], -15.0)
        self.assertAlmostEqual(cpu['relative_gain_pct'], 30.0)
        self.assertEqual((cpu['base']['min'], cpu['base']['max']), (40.0, 90.0))
        self.assertAlmostEqual(result['costs_mean']['rss_mib']['relative_gain_pct'], 100 * (310.0 - 155.0) / 310.0)

    def test_tail_uses_the_p95_of_each_run(self):
        base = self.run_of([process(t, cpu=float(t)) for t in range(21)])
        candidate = self.run_of([process(t, cpu=float(t) / 2) for t in range(21)])
        tail = comparator.compare_runs([base], [candidate])['tails_p95']['cpu_pct']
        self.assertAlmostEqual(tail['base']['median'], 19.0)
        self.assertAlmostEqual(tail['candidate']['median'], 9.5)

    def test_zero_base_gives_no_percentage(self):
        base = self.run_of(self.series(0.0))
        candidate = self.run_of(self.series(5.0))
        cpu = comparator.compare_runs([base], [candidate])['costs_mean']['cpu_pct']
        self.assertIsNone(cpu['relative_gain_pct'])
        self.assertEqual(cpu['gain_unavailable_reason'], 'base_zero_or_missing')
        self.assertEqual(cpu['median_paired_difference'], 5.0)

    def test_missing_base_gives_no_percentage_and_no_difference(self):
        base = self.run_of([process(t, cpu=10.0) for t in range(3)])
        candidate = self.run_of(self.series(5.0, rss=100.0))
        rss = comparator.compare_runs([base], [candidate])['costs_mean']['rss_mib']
        self.assertIsNone(rss['base'])
        self.assertIsNone(rss['relative_gain_pct'])
        self.assertIsNone(rss['median_paired_difference'])
        self.assertEqual(rss['gain_unavailable_reason'], 'base_zero_or_missing')

    def test_zero_candidate_against_positive_base_is_a_full_gain(self):
        cpu = comparator.compare_runs([self.run_of(self.series(8.0))], [self.run_of(self.series(0.0))])['costs_mean']['cpu_pct']
        self.assertEqual(cpu['relative_gain_pct'], 100.0)

    def test_regression_is_a_negative_gain(self):
        cpu = comparator.compare_runs([self.run_of(self.series(10.0))], [self.run_of(self.series(15.0))])['costs_mean']['cpu_pct']
        self.assertEqual(cpu['relative_gain_pct'], -50.0)

    def test_failures_report_the_worst_run_without_percentages(self):
        def failing(drops):
            return self.run_of(self.series(1.0) + [session(0, 1, drops_decode=0), session(1, 1, drops_decode=drops)])
        result = comparator.compare_runs([failing(2), failing(9)], [failing(1), failing(4)])
        self.assertEqual(result['failures_worst_run']['drops_decode'], {'base': 9, 'candidate': 4, 'difference': -5})
        self.assertEqual(result['failures_worst_run']['drops_render'], {'base': None, 'candidate': None, 'difference': None})

    def test_fps_is_reported_as_difference_only(self):
        base = self.run_of([session(t, 1, fps_presented=15.0) for t in range(3)])
        candidate = self.run_of([session(t, 1, fps_presented=12.0) for t in range(3)])
        fps = comparator.compare_runs([base], [candidate])['throughput']['fps_presented']
        self.assertEqual(fps['median_paired_difference'], -3.0)
        self.assertIsNone(fps['relative_gain_pct'])


class CommandLineTest(ComparatorTestCase):
    def invoke(self, base, candidate, out):
        with contextlib.redirect_stderr(io.StringIO()) as errors, contextlib.redirect_stdout(io.StringIO()):
            status = comparator.main(['--base', *base, '--candidate', *candidate, '--out', out, '--warmup-s', '0'])
        return status, errors.getvalue()

    def test_comparison_is_written_only_to_the_given_directory(self):
        base = self.fixture.make(self.series(10.0))
        candidate = self.fixture.make(self.series(5.0))
        with TemporaryDirectory() as out:
            status, _ = self.invoke([base], [candidate], out)
            written = json.loads((Path(out) / 'comparacao.json').read_text(encoding='utf-8'))
        self.assertEqual(status, 0)
        self.assertAlmostEqual(written['costs_mean']['cpu_pct']['relative_gain_pct'], 50.0)

    def test_incompatible_pair_exits_with_error_and_writes_nothing(self):
        base = self.fixture.make(self.series(10.0))
        candidate = self.fixture.make(self.series(5.0), decoder='hw')
        with TemporaryDirectory() as out:
            status, errors = self.invoke([base], [candidate], out)
            self.assertEqual(list(Path(out).iterdir()), [])
        self.assertEqual(status, 2)
        self.assertIn('decoder', errors)

    def test_output_inside_the_repository_is_refused(self):
        base = self.fixture.make(self.series(10.0))
        target = Path(__file__).resolve().parent / 'saida'
        status, _ = self.invoke([base], [base], str(target))
        self.assertEqual(status, 2)
        self.assertFalse(target.exists())

    def test_missing_run_files_exit_with_error(self):
        with TemporaryDirectory() as out, TemporaryDirectory() as empty:
            status, _ = self.invoke([empty], [empty], out)
        self.assertEqual(status, 2)


if __name__ == '__main__':
    unittest.main()
