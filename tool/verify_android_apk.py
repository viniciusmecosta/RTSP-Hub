import argparse
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile


APPLICATION_ID = 'com.rtsp.rtsp_view'
FORMATS = {
    'armeabi-v7a': 'elf32-littlearm',
    'arm64-v8a': 'elf64-littleaarch64',
    'x86_64': 'elf64-x86-64',
}
EXPORTS = {'rtsp_abi_version', 'rtsp_create', 'rtsp_step', 'rtsp_destroy'}
ALLOWED_NEEDED = {'libc.so', 'libdl.so', 'libm.so'}
LIBRARY = 'librtsp_ffi.so'


def parse_android_api(notes):
    match = re.search(r'NT_ANDROID_TYPE_IDENT\s+description data: ((?:[\da-fA-F]{2} ){4})', notes)
    if not match:
        return None
    return int.from_bytes(bytes.fromhex(match[1]), 'little')


def validate_library_metadata(abi, min_sdk, headers, notes, symbols):
    if f'file format {FORMATS[abi]}' not in headers:
        raise ValueError(f'{abi}: formato ELF incorreto')
    if parse_android_api(notes) != min_sdk:
        raise ValueError(f'{abi}: API nativa incompatível com minSdk {min_sdk}')
    alignments = re.findall(r'LOAD\s+.*?align 2\*\*(\d+)', headers)
    if not alignments or min(map(int, alignments)) < 14:
        raise ValueError(f'{abi}: alinhamento LOAD inválido {alignments}')
    exports = {line.split()[-1] for line in symbols.splitlines() if line.strip()}
    if exports != EXPORTS:
        raise ValueError(f'{abi}: exports inesperados {sorted(exports ^ EXPORTS)}')
    needed = re.findall(r'NEEDED\s+(\S+)', headers)
    unexpected_needed = sorted(set(needed) - ALLOWED_NEEDED)
    if unexpected_needed:
        raise ValueError(f'{abi}: dependências inesperadas {unexpected_needed}')
    return alignments, sorted(exports), needed


def validate_apk_manifest(apk, manifest):
    if f"package: name='{APPLICATION_ID}'" not in manifest:
        raise ValueError(f'{apk}: applicationId incorreto')
    sdk_match = re.search(r"sdkVersion:'(\d+)'", manifest)
    if not sdk_match:
        raise ValueError(f'{apk}: sdkVersion ausente no manifesto')
    return int(sdk_match[1])


def validate_apk_entries(apk, names, abi, legacy):
    abis = {abi} if abi else set(FORMATS)
    apps = sorted(name for name in names if name.endswith('/libapp.so'))
    if apps != sorted(f'lib/{arch}/libapp.so' for arch in abis):
        raise ValueError(f'{apk}: ABIs Flutter inesperadas {apps}')
    libraries = sorted(name for name in names if Path(name).name == LIBRARY)
    expected = [] if legacy else sorted(f'lib/{arch}/{LIBRARY}' for arch in abis)
    if libraries != expected:
        raise ValueError(f'{apk}: esperado {expected}, encontrado {libraries}')
    return libraries


def check_library(path, abi, min_sdk, runner=subprocess.check_output):
    headers = runner(['llvm-objdump', '-p', str(path)], text=True)
    notes = runner(['llvm-readelf', '-n', str(path)], text=True)
    symbols = runner(['llvm-nm', '-D', '--defined-only', str(path)], text=True)
    alignments, exports, needed = validate_library_metadata(abi, min_sdk, headers, notes, symbols)
    print(f'{abi}: API {min_sdk}, LOAD 2**{alignments}, exports {exports}, NEEDED {needed}')


def check_apk(apk, abi=None, legacy=False, runner=subprocess.check_output):
    manifest = runner(['aapt', 'dump', 'badging', str(apk)], text=True)
    min_sdk = validate_apk_manifest(apk, manifest)
    with ZipFile(apk) as archive, TemporaryDirectory() as tmp:
        libraries = validate_apk_entries(apk, archive.namelist(), abi, legacy)
        for name in libraries:
            check_library(archive.extract(name, tmp), name.split('/')[1], min_sdk, runner=runner)
    print(f'{apk}: OK')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('apk', type=Path)
    parser.add_argument('--abi', choices=FORMATS, help='ABI do split, omitir no universal')
    parser.add_argument('--legacy', action='store_true', help='Exigir ausência do núcleo Rust')
    args = parser.parse_args()
    check_apk(args.apk, args.abi, args.legacy)
