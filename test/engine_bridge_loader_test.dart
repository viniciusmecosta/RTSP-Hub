import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_library_locator.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native_ffi.dart';

Matcher _unavailable(EngineFallbackReason reason) => throwsA(
  isA<EngineUnavailableException>().having(
    (error) => error.reason,
    'reason',
    reason,
  ),
);

void main() {
  test('candidates stay inside the application directories', () {
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.linux,
        '/opt/rtsp_hub/rtsp_hub',
      ),
      ['/opt/rtsp_hub/lib/librtsp_ffi.so', '/opt/rtsp_hub/librtsp_ffi.so'],
    );
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.windows,
        r'C:\Program Files\RTSP Hub\rtsp_hub.exe',
      ),
      [r'C:\Program Files\RTSP Hub\rtsp_ffi.dll'],
    );
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.macos,
        '/Applications/RTSP Hub.app/Contents/MacOS/rtsp_hub',
      ),
      ['/Applications/RTSP Hub.app/Contents/Frameworks/librtsp_ffi.dylib'],
    );
    expect(
      EngineLibraryLocator.candidates(EngineHostPlatform.android, '/system/x'),
      ['librtsp_ffi.so'],
    );
    expect(
      EngineLibraryLocator.candidates(EngineHostPlatform.ios, '/var/app/x'),
      isEmpty,
    );
  });

  test('relative or traversing executables produce no candidates', () {
    expect(
      EngineLibraryLocator.candidates(EngineHostPlatform.linux, 'rtsp_hub'),
      isEmpty,
    );
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.linux,
        './bundle/rtsp_hub',
      ),
      isEmpty,
    );
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.linux,
        '/opt/../tmp/rtsp_hub',
      ),
      isEmpty,
    );
    expect(
      EngineLibraryLocator.candidates(
        EngineHostPlatform.windows,
        r'rtsp_hub.exe',
      ),
      isEmpty,
    );
  });

  test('desktop loader never opens bare names from the working directory', () {
    final opened = <String>[];
    final loader = EngineLibraryLoader(
      platform: EngineHostPlatform.windows,
      candidates: const ['rtsp_ffi.dll', r'.\rtsp_ffi.dll'],
      open: (path) {
        opened.add(path);
        throw ArgumentError(path);
      },
      exists: (_) => true,
    );
    expect(loader.load, _unavailable(EngineFallbackReason.libraryMissing));
    expect(opened, isEmpty);
  });

  test('missing files are skipped without calling the opener', () {
    final directory = Directory.systemTemp.createTempSync('engine_loader');
    addTearDown(() => directory.deleteSync(recursive: true));
    final opened = <String>[];
    final loader = EngineLibraryLoader(
      platform: EngineHostPlatform.linux,
      candidates: EngineLibraryLocator.candidates(
        EngineHostPlatform.linux,
        '${directory.path}/rtsp_hub',
      ),
      open: (path) {
        opened.add(path);
        return DynamicLibrary.process();
      },
    );
    expect(loader.load, _unavailable(EngineFallbackReason.libraryMissing));
    expect(opened, isEmpty);
  });

  test('android resolves the packaged library by name only', () {
    final opened = <String>[];
    final loader = EngineLibraryLoader(
      platform: EngineHostPlatform.android,
      candidates: const ['librtsp_ffi.so'],
      open: (path) {
        opened.add(path);
        throw ArgumentError(path);
      },
      exists: (_) => false,
    );
    expect(loader.load, _unavailable(EngineFallbackReason.libraryMissing));
    expect(opened, ['librtsp_ffi.so']);
  });

  test('unsupported platforms report unsupported before any lookup', () {
    const loader = EngineLibraryLoader(platform: null, candidates: []);
    expect(loader.load, _unavailable(EngineFallbackReason.unsupportedPlatform));
  });

  test('a library without the ABI symbols is rejected', () {
    final loader = EngineLibraryLoader(
      platform: EngineHostPlatform.linux,
      candidates: const ['/opt/rtsp_hub/lib/librtsp_ffi.so'],
      open: (_) => DynamicLibrary.process(),
      exists: (_) => true,
    );
    expect(
      () => FfiEngineNative.load(loader),
      _unavailable(EngineFallbackReason.libraryMissing),
    );
  });
}
