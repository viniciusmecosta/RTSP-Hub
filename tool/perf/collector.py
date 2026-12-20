import argparse
import hashlib
import json
import os
import platform
import signal
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from perf_schema import SCHEMA_VERSION, ensure_external_directory, normalize_sample, token_or_none


@dataclass(frozen=True)
class ProcessStat:
    pid: int
    ppid: int
    cpu_ticks: int
    threads: int
    rss_pages: int


def parse_stat(text):
    opening = text.find('(')
    closing = text.rfind(')')
    if opening < 0 or closing < opening:
        raise ValueError('stat inválido')
    fields = text[closing + 2:].split()
    return ProcessStat(
        pid=int(text[:opening]),
        ppid=int(fields[1]),
        cpu_ticks=int(fields[11]) + int(fields[12]),
        threads=int(fields[17]),
        rss_pages=int(fields[21]),
    )


def read_process_table(proc_root='/proc'):
    table = {}
    for entry in Path(proc_root).iterdir():
        if not entry.name.isdigit():
            continue
        try:
            stat = parse_stat((entry / 'stat').read_text(encoding='utf-8', errors='replace'))
        except (OSError, ValueError, IndexError):
            continue
        table[stat.pid] = stat
    return table


def descendants(table, root_pid):
    if root_pid not in table:
        return set()
    children = {}
    for stat in table.values():
        children.setdefault(stat.ppid, []).append(stat.pid)
    found = {root_pid}
    pending = [root_pid]
    while pending:
        for child in children.get(pending.pop(), ()):
            if child not in found:
                found.add(child)
                pending.append(child)
    return found


def normalized_cpu_pct(delta_cpu_seconds, wall_seconds, logical_cpus):
    if wall_seconds <= 0 or logical_cpus <= 0:
        return None
    return 100.0 * delta_cpu_seconds / (wall_seconds * logical_cpus)


class ProcessTreeSampler:
    def __init__(self, root_pid, logical_cpus, ticks_per_second, page_size):
        self.root_pid = root_pid
        self.logical_cpus = logical_cpus
        self.ticks_per_second = ticks_per_second
        self.page_size = page_size
        self.previous = None

    def sample(self, table, wall_seconds):
        members = descendants(table, self.root_pid)
        if not members:
            return None
        ticks = {pid: table[pid].cpu_ticks for pid in members}
        cpu_pct = None
        if self.previous is not None:
            previous_wall, previous_ticks = self.previous
            delta = sum(max(0, value - previous_ticks.get(pid, 0)) for pid, value in ticks.items())
            cpu_pct = normalized_cpu_pct(delta / self.ticks_per_second, wall_seconds - previous_wall, self.logical_cpus)
        self.previous = (wall_seconds, ticks)
        return {
            'cpu_pct': None if cpu_pct is None else round(cpu_pct, 3),
            'rss_mib': round(sum(table[pid].rss_pages for pid in members) * self.page_size / 1048576, 3),
            'threads': sum(table[pid].threads for pid in members),
            'processes': len(members),
        }


class SessionFeed:
    def __init__(self, path):
        self.path = None if path is None else Path(path)
        self.offset = 0

    def poll(self):
        if self.path is None:
            return []
        try:
            with self.path.open('rb') as handle:
                handle.seek(self.offset)
                data = handle.read()
        except OSError:
            return []
        end = data.rfind(b'\n')
        if end < 0:
            return []
        self.offset += end + 1
        records = []
        for line in data[:end].splitlines():
            try:
                records.append(json.loads(line))
            except ValueError:
                continue
        return records


def machine_label():
    try:
        raw = Path('/etc/machine-id').read_text(encoding='utf-8').strip()
    except OSError:
        raw = platform.node()
    return 'm' + hashlib.sha256(raw.encode('utf-8')).hexdigest()[:12]


def cpu_model():
    try:
        for line in Path('/proc/cpuinfo').read_text(encoding='utf-8', errors='replace').splitlines():
            if line.startswith('model name'):
                return line.split(':', 1)[1].strip()
    except OSError:
        pass
    return None


def build_manifest(config, started_epoch, logical_cpus):
    return {
        'schema_version': SCHEMA_VERSION,
        'collector': 'rtsp-hub-perf-collector/1',
        'scenario': config['scenario'],
        'platform': config['platform'],
        'machine': config['machine'],
        'variant': config['variant'],
        'sha': config['sha'],
        'flags': list(config['flags']),
        'decoder': config['decoder'],
        'renderer': config['renderer'],
        'input_w': config['input_w'],
        'input_h': config['input_h'],
        'profile': config['profile'],
        'fps_nominal': config['fps_nominal'],
        'quality': config['quality'],
        'round': config['round'],
        'interval_s': config['interval_s'],
        'duration_s': config['duration_s'],
        'logical_cpus': logical_cpus,
        'cpu_model': cpu_model(),
        'kernel': platform.release(),
        'started_epoch': started_epoch,
        'ended_epoch': None,
        'samples': 0,
        'stop_reason': None,
    }


def write_manifest(path, manifest):
    temporary = path.with_name(path.name + '.tmp')
    temporary.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    os.replace(temporary, path)


def collect(config, output, root_pid, stop, read_table=read_process_table, monotonic=time.monotonic,
            wall=time.time, sleep=time.sleep, logical_cpus=None, ticks_per_second=None, page_size=None):
    logical_cpus = logical_cpus or os.cpu_count() or 1
    ticks_per_second = ticks_per_second or os.sysconf('SC_CLK_TCK')
    page_size = page_size or os.sysconf('SC_PAGE_SIZE')
    series_path = output / 'series.jsonl'
    manifest_path = output / 'manifest.json'
    if series_path.exists():
        raise FileExistsError('series.jsonl já existe no diretório de saída.')
    manifest = build_manifest(config, round(wall(), 3), logical_cpus)
    write_manifest(manifest_path, manifest)
    sampler = ProcessTreeSampler(root_pid, logical_cpus, ticks_per_second, page_size)
    feed = SessionFeed(config.get('session_feed'))
    defaults = {key: config[key] for key in ('variant', 'scenario', 'decoder', 'renderer', 'input_w', 'input_h', 'quality', 'fps_nominal')}
    start = monotonic()
    interval = config['interval_s']
    duration = config['duration_s']
    count = 0
    reason = 'duration'
    next_tick = start
    with series_path.open('w', encoding='utf-8') as series:
        while True:
            now = monotonic()
            elapsed = now - start
            if stop.is_set():
                reason = 'interrupted'
                break
            if duration and elapsed > duration:
                break
            reading = sampler.sample(read_table(), now)
            if reading is None:
                reason = 'target_exited'
                break
            stamp = {'t_ms': int(round(elapsed * 1000)), 'epoch': round(wall(), 3)}
            records = [normalize_sample({**defaults, **stamp, **reading, 'active': True}, scope='process')]
            for raw in feed.poll():
                session = normalize_sample(raw, {**defaults, **stamp}, scope='session')
                if session is not None:
                    records.append(session)
            for record in records:
                series.write(json.dumps(record, separators=(',', ':')) + '\n')
            series.flush()
            count += len(records)
            next_tick += interval
            delay = next_tick - monotonic()
            if delay > 0:
                sleep(delay)
            else:
                next_tick = monotonic()
    manifest['ended_epoch'] = round(wall(), 3)
    manifest['samples'] = count
    manifest['stop_reason'] = reason
    write_manifest(manifest_path, manifest)
    return manifest


def parse_arguments(argv):
    parser = argparse.ArgumentParser(description='Amostra um PID e seus filhos a 1 Hz via /proc e grava série JSONL sanitizada.')
    parser.add_argument('--out', required=True, help='diretório externo ao repositório para manifest.json e series.jsonl')
    parser.add_argument('--pid', required=True, type=int)
    parser.add_argument('--scenario', required=True)
    parser.add_argument('--variant', required=True)
    parser.add_argument('--sha')
    parser.add_argument('--flag', action='append', default=[], dest='flags')
    parser.add_argument('--platform', default='linux')
    parser.add_argument('--machine')
    parser.add_argument('--decoder')
    parser.add_argument('--renderer')
    parser.add_argument('--input-w', type=int)
    parser.add_argument('--input-h', type=int)
    parser.add_argument('--profile', help='perfil de build, como release ou profile')
    parser.add_argument('--fps', type=float, dest='fps_nominal')
    parser.add_argument('--quality')
    parser.add_argument('--round', type=int, default=1)
    parser.add_argument('--duration', type=float, default=0.0, help='segundos; 0 segue até o alvo terminar')
    parser.add_argument('--interval', type=float, default=1.0)
    parser.add_argument('--session-feed', help='JSONL de amostras de sessão escrito pela instrumentação')
    return parser.parse_args(argv)


def config_from_arguments(arguments):
    if arguments.interval <= 0 or arguments.duration < 0:
        raise ValueError('Intervalo e duração inválidos.')
    flags = [token_or_none(flag) for flag in arguments.flags]
    if None in flags:
        raise ValueError('Flags devem ser tokens simples sem endereços.')
    config = {
        'scenario': token_or_none(arguments.scenario),
        'variant': token_or_none(arguments.variant),
        'sha': token_or_none(arguments.sha) if arguments.sha else None,
        'flags': flags,
        'platform': token_or_none(arguments.platform),
        'machine': token_or_none(arguments.machine) if arguments.machine else machine_label(),
        'decoder': token_or_none(arguments.decoder) if arguments.decoder else None,
        'renderer': token_or_none(arguments.renderer) if arguments.renderer else None,
        'input_w': arguments.input_w,
        'input_h': arguments.input_h,
        'profile': token_or_none(arguments.profile) if arguments.profile else None,
        'fps_nominal': arguments.fps_nominal,
        'quality': token_or_none(arguments.quality) if arguments.quality else None,
        'round': arguments.round,
        'interval_s': arguments.interval,
        'duration_s': arguments.duration,
        'session_feed': arguments.session_feed,
    }
    for required in ('scenario', 'variant', 'platform', 'machine'):
        if config[required] is None:
            raise ValueError(f'Valor inválido para {required}.')
    return config


def main(argv=None):
    arguments = parse_arguments(sys.argv[1:] if argv is None else argv)
    try:
        config = config_from_arguments(arguments)
        output = ensure_external_directory(arguments.out)
    except ValueError as error:
        print(error, file=sys.stderr)
        return 2
    stop = threading.Event()
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, lambda *_: stop.set())
    manifest = collect(config, output, arguments.pid, stop)
    print(f"{manifest['samples']} amostras, motivo {manifest['stop_reason']}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
