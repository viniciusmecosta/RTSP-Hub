import argparse
import json
import statistics
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from perf_schema import SCHEMA_VERSION, ensure_external_directory, normalize_sample, percentile

COMPATIBILITY_KEYS = ('scenario', 'platform', 'machine', 'decoder', 'input_w', 'input_h', 'profile', 'fps_nominal')
OPTIONAL_COMPATIBILITY_KEYS = ('adaptive', 'renderer')
DELTA_COUNTER_FIELDS = ('drops_decode', 'drops_render')
COUNTER_FIELDS = ('drops_decode', 'drops_render', 'reconnects')
PROCESS_FIELDS = ('cpu_pct', 'rss_mib', 'threads')
SESSION_FIELDS = ('queue_ms', 'fps_presented')
COST_FIELDS = ('cpu_pct', 'rss_mib', 'threads', 'queue_ms')
TAIL_FIELDS = ('cpu_pct', 'rss_mib', 'queue_ms')
DEFAULT_WARMUP_SECONDS = 120.0


class IncompatibleRuns(ValueError):
    def __init__(self, keys):
        super().__init__('Execuções incompatíveis em: ' + ', '.join(keys))
        self.keys = tuple(keys)


def load_samples(path):
    invalid = duplicates = out_of_order = 0
    seen = set()
    samples = []
    highest = None
    for line in Path(path).read_text(encoding='utf-8').splitlines():
        if not line.strip():
            continue
        try:
            sample = normalize_sample(json.loads(line))
        except ValueError:
            sample = None
        if sample is None:
            invalid += 1
            continue
        key = (sample['scope'], sample['session_id'], sample['generation'], sample['t_ms'])
        if key in seen:
            duplicates += 1
            continue
        seen.add(key)
        if highest is not None and sample['t_ms'] < highest:
            out_of_order += 1
        highest = sample['t_ms'] if highest is None else max(highest, sample['t_ms'])
        samples.append(sample)
    samples.sort(key=lambda item: item['t_ms'])
    return samples, {'invalid_lines': invalid, 'duplicates': duplicates, 'out_of_order': out_of_order}


def delta_counter_total(samples, field):
    total = 0
    observed = False
    resets = 0
    for sample in samples:
        value = sample[field]
        if value is None:
            continue
        observed = True
        if value < 0:
            resets += 1
            continue
        total += value
    return (total if observed else None), resets


def counter_total(samples, field):
    total = 0
    observed = False
    resets = 0
    previous = None
    for sample in samples:
        value = sample[field]
        if value is None:
            continue
        observed = True
        generation = sample['generation']
        if previous is not None:
            previous_generation, previous_value = previous
            if generation == previous_generation and value >= previous_value:
                total += value - previous_value
            else:
                resets += 1
        previous = (generation, value)
    return (total if observed else None), resets


def count_transitions(values):
    sequence = [value for value in values if value is not None]
    return sum(1 for before, after in zip(sequence, sequence[1:]) if before != after)


def delivery_key(sample):
    key = (sample['quality'], sample['input_w'], sample['input_h'])
    return None if key == (None, None, None) else key


def distribution(values):
    if not values:
        return None
    return {
        'n': len(values),
        'mean': statistics.fmean(values),
        'p50': percentile(values, 0.5),
        'p95': percentile(values, 0.95),
        'max': max(values),
    }


def summarize_samples(samples, warmup_seconds=DEFAULT_WARMUP_SECONDS):
    window = [sample for sample in samples if sample['t_ms'] >= warmup_seconds * 1000]
    process = [sample for sample in window if sample['scope'] == 'process']
    sessions = {}
    for sample in window:
        if sample['scope'] == 'session':
            sessions.setdefault(sample['session_id'], []).append(sample)
    session_samples = [sample for group in sessions.values() for sample in group]
    metrics = {
        field: distribution([sample[field] for sample in pool if sample[field] is not None])
        for fields, pool in ((PROCESS_FIELDS, process), (SESSION_FIELDS, session_samples))
        for field in fields
    }
    counters = {}
    resets = 0
    for field in COUNTER_FIELDS:
        aggregator = delta_counter_total if field in DELTA_COUNTER_FIELDS else counter_total
        totals = [aggregator(group, field) for group in sessions.values()]
        observed = [total for total, _ in totals if total is not None]
        counters[field] = sum(observed) if observed else None
        resets += sum(count for _, count in totals)
    reopens = sum(count_transitions([sample['generation'] for sample in group]) for group in sessions.values())
    quality_changes = sum(count_transitions([delivery_key(sample) for sample in group]) for group in sessions.values())
    qualities = sorted({sample['quality'] for sample in window if sample['quality'] is not None})
    return {
        'metrics': metrics,
        'counters': counters,
        'reopens': reopens,
        'counter_resets': resets,
        'quality_changes': quality_changes,
        'qualities': qualities,
        'sessions': len(sessions),
        'samples_in_window': len(window),
    }


def load_run(path, warmup_seconds=DEFAULT_WARMUP_SECONDS):
    directory = Path(path)
    manifest = json.loads((directory / 'manifest.json').read_text(encoding='utf-8'))
    samples, quality = load_samples(directory / 'series.jsonl')
    summary = summarize_samples(samples, warmup_seconds)
    summary['data_quality'] = quality
    return {'manifest': manifest, 'summary': summary}


def present_optional_keys(runs):
    return tuple(
        key for key in OPTIONAL_COMPATIBILITY_KEYS
        if any(run['manifest'].get(key) is not None for run in runs)
    )


def check_compatibility(runs):
    keys = COMPATIBILITY_KEYS + present_optional_keys(runs)
    differing = [
        key for key in keys
        if len({json.dumps(run['manifest'].get(key)) for run in runs}) > 1
    ]
    if differing:
        raise IncompatibleRuns(differing)


def relative_gain(base, candidate):
    if base is None or candidate is None or base <= 0:
        return None
    return 100.0 * (base - candidate) / base


def side_summary(values):
    present = [value for value in values if value is not None]
    if not present:
        return None
    return {
        'median': statistics.median(present),
        'min': min(present),
        'max': max(present),
        'values': values,
    }


def paired_differences(base_values, candidate_values):
    return [
        None if base is None or candidate is None else candidate - base
        for base, candidate in zip(base_values, candidate_values)
    ]


def compare_metric(base_values, candidate_values, blocked_reason=None):
    base = side_summary(base_values)
    candidate = side_summary(candidate_values)
    differences = paired_differences(base_values, candidate_values)
    present = [value for value in differences if value is not None]
    gain = relative_gain(None if base is None else base['median'], None if candidate is None else candidate['median'])
    reason = blocked_reason
    if reason is not None:
        gain = None
    elif gain is None:
        reason = 'candidate_missing' if base is not None and base['median'] > 0 else 'base_zero_or_missing'
    return {
        'base': base,
        'candidate': candidate,
        'paired_differences': differences,
        'median_paired_difference': statistics.median(present) if present else None,
        'relative_gain_pct': gain,
        'gain_unavailable_reason': reason,
    }


def stat_values(runs, field, statistic):
    return [None if run['summary']['metrics'][field] is None else run['summary']['metrics'][field][statistic] for run in runs]


def quality_confounded(base_runs, candidate_runs):
    changed = any(run['summary']['quality_changes'] > 0 for run in base_runs + candidate_runs)
    sets = {tuple(run['summary']['qualities']) for run in base_runs + candidate_runs}
    return changed or len(sets) > 1


def failure_values(runs, field):
    return [run['summary']['counters'][field] if field in COUNTER_FIELDS else run['summary'][field] for run in runs]


def compare_runs(base_runs, candidate_runs):
    if not base_runs or len(base_runs) != len(candidate_runs):
        raise ValueError('Cada lado precisa do mesmo número de execuções, pelo menos uma.')
    check_compatibility(base_runs + candidate_runs)
    blocked = 'quality_changed' if quality_confounded(base_runs, candidate_runs) else None
    compatibility_keys = COMPATIBILITY_KEYS + present_optional_keys(base_runs + candidate_runs)
    comparison = {
        'schema_version': SCHEMA_VERSION,
        'pairs': len(base_runs),
        'compatibility': {key: base_runs[0]['manifest'].get(key) for key in compatibility_keys},
        'base': {'variants': sorted({str(run['manifest'].get('variant')) for run in base_runs}), 'shas': [run['manifest'].get('sha') for run in base_runs]},
        'candidate': {'variants': sorted({str(run['manifest'].get('variant')) for run in candidate_runs}), 'shas': [run['manifest'].get('sha') for run in candidate_runs]},
        'quality_confounded': blocked is not None,
        'costs_mean': {
            field: compare_metric(stat_values(base_runs, field, 'mean'), stat_values(candidate_runs, field, 'mean'), blocked)
            for field in COST_FIELDS
        },
        'tails_p95': {
            field: compare_metric(stat_values(base_runs, field, 'p95'), stat_values(candidate_runs, field, 'p95'), blocked)
            for field in TAIL_FIELDS
        },
        'throughput': {
            'fps_presented': compare_metric(stat_values(base_runs, 'fps_presented', 'mean'), stat_values(candidate_runs, 'fps_presented', 'mean'), 'not_a_cost'),
        },
        'failures_worst_run': {},
        'runs': {'base': [run['summary'] for run in base_runs], 'candidate': [run['summary'] for run in candidate_runs]},
    }
    for field in COUNTER_FIELDS + ('reopens',):
        base_values, candidate_values = (failure_values(runs, field) for runs in (base_runs, candidate_runs))
        worst_base = max((value for value in base_values if value is not None), default=None)
        worst_candidate = max((value for value in candidate_values if value is not None), default=None)
        comparison['failures_worst_run'][field] = {
            'base': worst_base,
            'candidate': worst_candidate,
            'difference': None if worst_base is None or worst_candidate is None else worst_candidate - worst_base,
        }
    return comparison


def parse_arguments(argv):
    parser = argparse.ArgumentParser(description='Compara execuções do coletor, offline.')
    parser.add_argument('--base', required=True, nargs='+', help='diretórios das execuções da base, na ordem dos pares')
    parser.add_argument('--candidate', required=True, nargs='+', help='diretórios das execuções do candidato, na ordem dos pares')
    parser.add_argument('--out', required=True, help='diretório externo ao repositório para comparacao.json')
    parser.add_argument('--warmup-s', type=float, default=DEFAULT_WARMUP_SECONDS, help='segundos iniciais descartados de cada execução')
    return parser.parse_args(argv)


def main(argv=None):
    arguments = parse_arguments(sys.argv[1:] if argv is None else argv)
    try:
        output = ensure_external_directory(arguments.out)
        base = [load_run(path, arguments.warmup_s) for path in arguments.base]
        candidate = [load_run(path, arguments.warmup_s) for path in arguments.candidate]
        comparison = compare_runs(base, candidate)
    except (ValueError, OSError) as error:
        print(error, file=sys.stderr)
        return 2
    target = output / 'comparacao.json'
    target.write_text(json.dumps(comparison, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    print(target)
    return 0


if __name__ == '__main__':
    sys.exit(main())
