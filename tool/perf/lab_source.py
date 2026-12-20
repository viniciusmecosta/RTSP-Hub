import argparse
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from perf_schema import ensure_external_directory

FONT_CANDIDATES = (
    '/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf',
    '/usr/share/fonts/dejavu/DejaVuSansMono.ttf',
    '/usr/share/fonts/TTF/DejaVuSansMono.ttf',
)


@dataclass(frozen=True)
class SourceConfig:
    width: int = 1280
    height: int = 720
    fps: int = 15
    gop_seconds: int = 2
    bitrate_kbps: int = 2000
    duration_s: int = 0
    url: str = 'rtsp://127.0.0.1:8554/lab'
    font: str = ''

    def validate(self):
        if min(self.width, self.height, self.fps, self.gop_seconds, self.bitrate_kbps) <= 0 or self.duration_s < 0:
            raise ValueError('Parâmetros de vídeo inválidos.')
        if self.width % 2 or self.height % 2:
            raise ValueError('Largura e altura devem ser pares para yuv420p.')

    @property
    def gop_frames(self):
        return self.fps * self.gop_seconds


def overlay_filter(config):
    font = f":fontfile={config.font}" if config.font else ''
    size = max(16, config.height // 12)
    return (
        "drawtext=text='N %{frame_num}  %{pts\\:hms}'"
        f"{font}:x=(w-text_w)/2:y=h-text_h-{size // 2}:fontsize={size}"
        ':fontcolor=white:box=1:boxcolor=black@0.7:boxborderw=8'
    )


def encoder_arguments(config):
    gop = str(config.gop_frames)
    rate = f'{config.bitrate_kbps}k'
    return [
        '-c:v', 'libx264', '-preset', 'veryfast', '-tune', 'zerolatency',
        '-profile:v', 'main', '-pix_fmt', 'yuv420p', '-bf', '0',
        '-g', gop, '-keyint_min', gop, '-sc_threshold', '0',
        '-b:v', rate, '-maxrate', rate, '-bufsize', f'{config.bitrate_kbps * 2}k',
        '-r', str(config.fps), '-an',
    ]


def build_command(config, ffmpeg='ffmpeg', output_file=None):
    config.validate()
    source = f'testsrc2=size={config.width}x{config.height}:rate={config.fps},{overlay_filter(config)}'
    command = [ffmpeg, '-hide_banner', '-loglevel', 'warning', '-re', '-f', 'lavfi', '-i', source]
    command += encoder_arguments(config)
    if config.duration_s:
        command += ['-t', str(config.duration_s)]
    if output_file is not None:
        return command + ['-y', str(output_file)]
    return command + ['-f', 'rtsp', '-rtsp_transport', 'tcp', config.url]


def validate_url(url):
    parts = urlsplit(url)
    if parts.scheme != 'rtsp' or not parts.hostname or parts.username or parts.password:
        raise ValueError('Use rtsp://host:porta/caminho sem credenciais.')
    return url


def parse_arguments(argv):
    defaults = SourceConfig()
    parser = argparse.ArgumentParser(description='Fonte RTSP de laboratório: testsrc2 com contador, H.264, cadência e GOP fixos.')
    parser.add_argument('--width', type=int, default=defaults.width)
    parser.add_argument('--height', type=int, default=defaults.height)
    parser.add_argument('--fps', type=int, default=defaults.fps)
    parser.add_argument('--gop-seconds', type=int, default=defaults.gop_seconds)
    parser.add_argument('--bitrate-kbps', type=int, default=defaults.bitrate_kbps)
    parser.add_argument('--duration', type=int, default=0, help='segundos; 0 sem limite')
    parser.add_argument('--url', default=defaults.url, help='destino RTSP em um servidor de laboratório já em execução')
    parser.add_argument('--font')
    parser.add_argument('--ffmpeg', default=shutil.which('ffmpeg') or 'ffmpeg')
    parser.add_argument('--file', help='grava um arquivo no diretório externo informado, sem servidor RTSP')
    parser.add_argument('--print-command', action='store_true')
    return parser.parse_args(argv)


def main(argv=None):
    arguments = parse_arguments(sys.argv[1:] if argv is None else argv)
    font = arguments.font or next((path for path in FONT_CANDIDATES if Path(path).is_file()), '')
    try:
        config = SourceConfig(arguments.width, arguments.height, arguments.fps, arguments.gop_seconds,
                              arguments.bitrate_kbps, arguments.duration, validate_url(arguments.url), font)
        output_file = None
        if arguments.file:
            target = Path(arguments.file).expanduser()
            output_file = ensure_external_directory(target.parent) / target.name
        command = build_command(config, arguments.ffmpeg, output_file)
    except ValueError as error:
        print(error, file=sys.stderr)
        return 2
    if arguments.print_command:
        print(' '.join(command))
        return 0
    return subprocess.call(command)


if __name__ == '__main__':
    sys.exit(main())
