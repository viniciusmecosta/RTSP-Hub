import argparse
import re
import subprocess
import sys
from pathlib import Path

CONVENTIONAL = re.compile(r'^([a-zA-Z]+)(?:\([^)]+\))?(!)?:\s+(.+)$')

SECTIONS = (
    ('feat', 'Novidades'),
    ('fix', 'Correções'),
    ('perf', 'Desempenho'),
    ('maintenance', 'Manutenção'),
    ('other', 'Outros'),
)

MAINTENANCE_TYPES = {'build', 'chore', 'ci', 'docs', 'refactor', 'style', 'test'}


def is_noise(subject):
    return (
        subject.startswith('Merge ')
        or subject.startswith('Revert "Merge ')
        or re.fullmatch(r'chore: atualiza versao para [0-9.]+', subject, re.IGNORECASE) is not None
    )


def parse_commit(subject):
    match = CONVENTIONAL.match(subject)
    if match is None:
        return 'other', subject.strip(), False
    kind, breaking, description = match.groups()
    kind = kind.lower()
    if kind not in {'feat', 'fix', 'perf'}:
        kind = 'maintenance' if kind in MAINTENANCE_TYPES else 'other'
    return kind, description.strip(), bool(breaking)


def render_release_notes(tag, subjects, version):
    grouped = {key: [] for key, _ in SECTIONS}
    for subject in subjects:
        if not subject.strip() or is_noise(subject):
            continue
        key, description, breaking = parse_commit(subject)
        suffix = ' (quebrante)' if breaking else ''
        grouped[key].append(f'- {description}{suffix}')

    lines = []
    sections = [(title, grouped[key]) for key, title in SECTIONS if grouped[key]]
    if sections:
        lines.append('## O que mudou')
        for title, items in sections:
            lines.extend(['', f'### {title}', *items])
    else:
        lines.append('## O que mudou')
        lines.append('')
        lines.append('- Sem alterações registradas.')

    lines.extend([
        '',
        '## Instaladores',
        '',
        f'- **Android:** `RTSP-Hub-{version}-android-universal.apk`, '
        f'`RTSP-Hub-{version}-android-armeabi-v7a.apk`, '
        f'`RTSP-Hub-{version}-android-arm64-v8a.apk`, '
        f'`RTSP-Hub-{version}-android-x86_64.apk`',
        '  - Instalações até a 0.3.0 usavam outra assinatura: exporte o backup no aplicativo e '
        'desinstale antes de instalar esta versão.',
        f'- **Linux (x64):** `rtsp-hub_{version}_amd64.deb` (Ubuntu/Debian) ou '
        f'`RTSP-Hub-{version}-linux-x64.tar.xz` (portátil)',
        f'- **Windows (x64):** `RTSP-Hub-Setup-{version}-x64.exe` (instalador) ou '
        f'`RTSP-Hub-{version}-windows-x64-portable.zip` (portátil)',
        '- **Integridade:** `SHA256SUMS`',
        '',
    ])
    return '\n'.join(lines)


def git_output(*arguments):
    result = subprocess.run(
        ['git', *arguments], capture_output=True, text=True, check=False
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or f'git {" ".join(arguments)} falhou')
    return result.stdout


def is_ancestor(candidate, tag):
    result = subprocess.run(
        ['git', 'merge-base', '--is-ancestor', candidate, tag], check=False
    )
    return result.returncode == 0


def previous_tag(tag):
    tags = [item for item in git_output('tag', '--list', 'v*', '--sort=-v:refname').splitlines() if item and item != tag]
    for candidate in tags:
        if is_ancestor(candidate, tag):
            return candidate
    return None


def main(argv=None):
    parser = argparse.ArgumentParser(description='Gera as notas de release a partir dos commits.')
    parser.add_argument('--tag', required=True)
    parser.add_argument('--output')
    args = parser.parse_args(argv)
    version = args.tag[1:] if args.tag.startswith('v') else args.tag
    try:
        previous = previous_tag(args.tag)
        revision = f'{previous}..{args.tag}' if previous else args.tag
        subjects = git_output('log', '--no-merges', '--format=%s', revision).splitlines()
    except RuntimeError as error:
        print(str(error), file=sys.stderr)
        return 1
    notes = render_release_notes(args.tag, subjects, version)
    if args.output:
        Path(args.output).write_text(notes, encoding='utf-8')
    else:
        print(notes, end='')
    return 0


if __name__ == '__main__':
    sys.exit(main())
