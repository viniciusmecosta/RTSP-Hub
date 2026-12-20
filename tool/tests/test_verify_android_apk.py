import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify_android_apk import (
    FORMATS,
    check_apk,
    parse_android_api,
    validate_apk_entries,
    validate_apk_manifest,
    validate_library_metadata,
)


def valid_headers(abi, align='14', needed=('libdl.so', 'libm.so', 'libc.so')):
    needed_lines = '\n'.join(f'  NEEDED               {item}' for item in needed)
    return (
        f'librtsp_ffi.so: file format {FORMATS[abi]}\n'
        f'    LOAD off 0x00000000 vaddr 0x00000000 align 2**{align}\n'
        f'{needed_lines}\n'
    )


def valid_notes(api=24):
    raw = ' '.join(f'{byte:02x}' for byte in api.to_bytes(4, 'little')) + ' '
    return f'Android 0x00000084 NT_ANDROID_TYPE_IDENT description data: {raw}72 32 38\n'


VALID_SYMBOLS = (
    '0000000000001000 T rtsp_abi_version\n'
    '0000000000001100 T rtsp_create\n'
    '0000000000001200 T rtsp_destroy\n'
    '0000000000001300 T rtsp_step\n'
)

VALID_MANIFEST = "package: name='com.rtsp.rtsp_view' versionCode='1' versionName='0.2.0'\nsdkVersion:'24'\n"


class VerifyAndroidApkTest(unittest.TestCase):
    def test_accepts_valid_library_for_all_supported_abis(self):
        for abi in FORMATS:
            with self.subTest(abi=abi):
                alignments, exports, needed = validate_library_metadata(
                    abi,
                    24,
                    valid_headers(abi),
                    valid_notes(24),
                    VALID_SYMBOLS,
                )
                self.assertEqual(alignments, ['14'])
                self.assertEqual(exports, ['rtsp_abi_version', 'rtsp_create', 'rtsp_destroy', 'rtsp_step'])
                self.assertEqual(needed, ['libdl.so', 'libm.so', 'libc.so'])

    def test_rejects_invalid_elf_metadata(self):
        with self.assertRaisesRegex(ValueError, 'formato ELF'):
            validate_library_metadata('arm64-v8a', 24, valid_headers('x86_64'), valid_notes(24), VALID_SYMBOLS)
        with self.assertRaisesRegex(ValueError, 'API nativa'):
            validate_library_metadata('arm64-v8a', 24, valid_headers('arm64-v8a'), valid_notes(26), VALID_SYMBOLS)
        self.assertIsNone(parse_android_api('no note'))
        with self.assertRaisesRegex(ValueError, 'alinhamento LOAD'):
            validate_library_metadata('armeabi-v7a', 24, valid_headers('armeabi-v7a', align='12'), valid_notes(24), VALID_SYMBOLS)
        with self.assertRaisesRegex(ValueError, 'exports inesperados'):
            validate_library_metadata('arm64-v8a', 24, valid_headers('arm64-v8a'), valid_notes(24), VALID_SYMBOLS + '0000 T extra_fn\n')
        with self.assertRaisesRegex(ValueError, 'dependências inesperadas'):
            validate_library_metadata(
                'arm64-v8a',
                24,
                valid_headers('arm64-v8a', needed=('libc.so', 'libc++_shared.so')),
                valid_notes(24),
                VALID_SYMBOLS,
            )

    def test_validates_manifest_application_id_and_sdk_version(self):
        self.assertEqual(validate_apk_manifest('app.apk', VALID_MANIFEST), 24)
        with self.assertRaisesRegex(ValueError, 'applicationId'):
            validate_apk_manifest('app.apk', "package: name='com.example.other'\nsdkVersion:'24'\n")
        with self.assertRaisesRegex(ValueError, 'sdkVersion'):
            validate_apk_manifest('app.apk', "package: name='com.rtsp.rtsp_view'\n")

    def test_validates_universal_split_and_legacy_apk_entries(self):
        universal = [
            'lib/armeabi-v7a/libapp.so',
            'lib/arm64-v8a/libapp.so',
            'lib/x86_64/libapp.so',
            'lib/armeabi-v7a/librtsp_ffi.so',
            'lib/arm64-v8a/librtsp_ffi.so',
            'lib/x86_64/librtsp_ffi.so',
        ]
        self.assertEqual(len(validate_apk_entries('u.apk', universal, None, False)), 3)
        with self.assertRaisesRegex(ValueError, 'esperado'):
            validate_apk_entries('u.apk', universal, None, True)

        legacy = universal[:3]
        self.assertEqual(validate_apk_entries('l.apk', legacy, None, True), [])
        with self.assertRaisesRegex(ValueError, 'esperado'):
            validate_apk_entries('l.apk', legacy, None, False)

        split = ['lib/arm64-v8a/libapp.so', 'lib/arm64-v8a/librtsp_ffi.so']
        self.assertEqual(validate_apk_entries('s.apk', split, 'arm64-v8a', False), ['lib/arm64-v8a/librtsp_ffi.so'])
        with self.assertRaisesRegex(ValueError, 'ABIs Flutter'):
            validate_apk_entries('s.apk', universal, 'arm64-v8a', False)

    def test_check_apk_verifies_extracted_libraries_and_legacy_absence(self):
        with TemporaryDirectory() as directory:
            apk = Path(directory) / 'app-arm64-v8a-release.apk'
            with ZipFile(apk, 'w') as archive:
                archive.writestr('lib/arm64-v8a/libapp.so', b'app')
                archive.writestr('lib/arm64-v8a/librtsp_ffi.so', b'ffi')

            def fake_runner(command, text=True):
                tool = command[0]
                if tool == 'aapt':
                    return VALID_MANIFEST
                if tool == 'llvm-objdump':
                    return valid_headers('arm64-v8a')
                if tool == 'llvm-readelf':
                    return valid_notes(24)
                if tool == 'llvm-nm':
                    return VALID_SYMBOLS
                raise AssertionError(command)

            check_apk(apk, abi='arm64-v8a', legacy=False, runner=fake_runner)

            legacy_apk = Path(directory) / 'app-legacy.apk'
            with ZipFile(legacy_apk, 'w') as archive:
                for abi in FORMATS:
                    archive.writestr(f'lib/{abi}/libapp.so', b'app')
            check_apk(legacy_apk, abi=None, legacy=True, runner=fake_runner)


if __name__ == '__main__':
    unittest.main()
