import math
import re
from pathlib import Path

SCHEMA_VERSION = 1
REPOSITORY_ROOT = Path(__file__).resolve().parents[2]

SAMPLE_FIELDS = (
    't_ms', 'epoch', 'scope', 'session_id', 'generation', 'variant', 'scenario', 'active',
    'input_w', 'input_h', 'texture_w', 'texture_h', 'decoder', 'renderer', 'quality',
    'cpu_pct', 'rss_mib', 'threads', 'processes', 'gpu_pct', 'queue_ms',
    'drops_decode', 'drops_render', 'fps_nominal', 'fps_decoded', 'fps_presented', 'reconnects',
)
TEXT_FIELDS = frozenset({'scope', 'session_id', 'variant', 'scenario', 'decoder', 'renderer', 'quality'})
INTEGER_FIELDS = frozenset({
    'generation', 'input_w', 'input_h', 'texture_w', 'texture_h', 'threads', 'processes',
    'drops_decode', 'drops_render', 'reconnects',
})
BOOLEAN_FIELDS = frozenset({'active'})
NUMBER_FIELDS = frozenset(SAMPLE_FIELDS) - TEXT_FIELDS - INTEGER_FIELDS - BOOLEAN_FIELDS
SCOPES = ('process', 'session')

TOKEN = re.compile(r'[A-Za-z0-9_.=+-]{1,64}')
ADDRESS = re.compile(r'[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+')


def token_or_none(value):
    if isinstance(value, str) and TOKEN.fullmatch(value) and not ADDRESS.search(value):
        return value
    return None


def number_or_none(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if not math.isfinite(value):
        return None
    return value


def integer_or_none(value):
    number = number_or_none(value)
    if number is None or number != int(number):
        return None
    return int(number)


def normalize_sample(raw, defaults=None, scope=None):
    if not isinstance(raw, dict):
        return None
    merged = dict(defaults or {})
    merged.update({key: value for key, value in raw.items() if value is not None})
    sample = {}
    for field in SAMPLE_FIELDS:
        value = merged.get(field)
        if field in TEXT_FIELDS:
            sample[field] = token_or_none(value)
        elif field in INTEGER_FIELDS:
            sample[field] = integer_or_none(value)
        elif field in BOOLEAN_FIELDS:
            sample[field] = value if isinstance(value, bool) else None
        else:
            sample[field] = number_or_none(value)
    if sample['t_ms'] is None:
        return None
    if scope is not None:
        sample['scope'] = scope
    elif sample['scope'] not in SCOPES:
        sample['scope'] = 'session' if sample['session_id'] is not None else 'process'
    return sample


def ensure_external_directory(path):
    target = Path(path).expanduser().resolve()
    if target == REPOSITORY_ROOT or REPOSITORY_ROOT in target.parents:
        raise ValueError('O diretório de saída deve ficar fora do repositório.')
    target.mkdir(parents=True, exist_ok=True)
    return target


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return None
    position = (len(ordered) - 1) * fraction
    lower = math.floor(position)
    upper = math.ceil(position)
    if lower == upper:
        return float(ordered[lower])
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)
