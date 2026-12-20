import 'dart:ffi';
import 'dart:io' show File, Platform;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'engine_abi.dart';
import 'engine_library_locator.dart';
import 'engine_native.dart';

typedef _AbiVersionNative = Uint32 Function();
typedef _AbiVersion = int Function();
typedef _CreateNative = Int32 Function(Pointer<Uint8>, Uint32, Pointer<Uint64>);
typedef _Create = int Function(Pointer<Uint8>, int, Pointer<Uint64>);
typedef _StepNative = Int32 Function(
  Uint64,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint8>,
  Uint32,
  Pointer<Uint32>,
);
typedef _Step = int Function(
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
  Pointer<Uint32>,
);
typedef _DestroyNative = Int32 Function(Uint64);
typedef _Destroy = int Function(int);

final class EngineLibraryLoader {
  const EngineLibraryLoader({
    required this.platform,
    required this.candidates,
    this.open = DynamicLibrary.open,
    this.exists = _fileExists,
  });

  factory EngineLibraryLoader.forCurrentPlatform() {
    final platform = currentEngineHostPlatform();
    return EngineLibraryLoader(
      platform: platform,
      candidates: platform == null
          ? const []
          : EngineLibraryLocator.candidates(
              platform,
              Platform.resolvedExecutable,
            ),
    );
  }

  final EngineHostPlatform? platform;
  final List<String> candidates;
  final DynamicLibrary Function(String path) open;
  final bool Function(String path) exists;

  EngineFallbackReason? preflightReason() {
    final platform = this.platform;
    if (platform == null || candidates.isEmpty) {
      return EngineFallbackReason.unsupportedPlatform;
    }
    for (final candidate in candidates) {
      if (EngineLibraryLocator.allowsSystemLookup(platform, candidate)) {
        return null;
      }
      if (EngineLibraryLocator.isAbsolute(platform, candidate) &&
          exists(candidate)) {
        return null;
      }
    }
    return EngineFallbackReason.libraryMissing;
  }

  DynamicLibrary load() {
    final platform = this.platform;
    if (platform == null || candidates.isEmpty) {
      throw const EngineUnavailableException(
        EngineFallbackReason.unsupportedPlatform,
      );
    }
    for (final candidate in candidates) {
      final permitted =
          EngineLibraryLocator.allowsSystemLookup(platform, candidate) ||
          (EngineLibraryLocator.isAbsolute(platform, candidate) &&
              exists(candidate));
      if (!permitted) continue;
      try {
        return open(candidate);
      } on Object {
        continue;
      }
    }
    throw const EngineUnavailableException(EngineFallbackReason.libraryMissing);
  }

  static bool _fileExists(String path) => File(path).existsSync();
}

EngineHostPlatform? currentEngineHostPlatform() {
  if (Platform.isAndroid) return EngineHostPlatform.android;
  if (Platform.isLinux) return EngineHostPlatform.linux;
  if (Platform.isWindows) return EngineHostPlatform.windows;
  if (Platform.isMacOS) return EngineHostPlatform.macos;
  if (Platform.isIOS) return EngineHostPlatform.ios;
  if (Platform.isFuchsia) return EngineHostPlatform.fuchsia;
  return null;
}

EngineNative createPlatformEngineNative() =>
    FfiEngineNative.load(EngineLibraryLoader.forCurrentPlatform());

final class FfiEngineNative implements EngineNative {
  FfiEngineNative._(this._abiVersion, this._create, this._step, this._destroy);

  factory FfiEngineNative.load(EngineLibraryLoader loader) {
    final library = loader.load();
    final _AbiVersion abiVersion;
    try {
      abiVersion = library.lookupFunction<_AbiVersionNative, _AbiVersion>(
        'rtsp_abi_version',
        isLeaf: true,
      );
    } on ArgumentError {
      throw const EngineUnavailableException(
        EngineFallbackReason.libraryMissing,
      );
    }
    try {
      return FfiEngineNative._(
        abiVersion,
        library.lookupFunction<_CreateNative, _Create>(
          'rtsp_create',
          isLeaf: true,
        ),
        library.lookupFunction<_StepNative, _Step>('rtsp_step', isLeaf: true),
        library.lookupFunction<_DestroyNative, _Destroy>(
          'rtsp_destroy',
          isLeaf: true,
        ),
      );
    } on ArgumentError {
      throw const EngineUnavailableException(EngineFallbackReason.abiMismatch);
    }
  }

  final _AbiVersion _abiVersion;
  final _Create _create;
  final _Step _step;
  final _Destroy _destroy;

  @override
  int abiVersion() => _abiVersion();

  @override
  EngineCreateResult create(Uint8List config) {
    Pointer<Uint8>? input;
    Pointer<Uint64>? handle;
    try {
      input = _copyIn(config);
      handle = malloc<Uint64>();
      handle.value = 0;
      final status = _create(input, config.length, handle);
      return (status: status, handle: handle.value);
    } finally {
      if (input != null) malloc.free(input);
      if (handle != null) malloc.free(handle);
    }
  }

  @override
  EngineStepResult step(int handle, Uint8List input, int capacity) {
    if (input.length > EngineLimits.maxBatchBytes ||
        capacity <= 0 ||
        capacity > EngineLimits.maxBatchBytes) {
      return (status: EngineStatus.limit.code, written: 0, output: null);
    }
    Pointer<Uint8>? request;
    Pointer<Uint8>? response;
    Pointer<Uint32>? written;
    try {
      request = _copyIn(input);
      response = malloc<Uint8>(capacity);
      written = malloc<Uint32>();
      written.value = 0;
      final status = _step(
        handle,
        request,
        input.length,
        response,
        capacity,
        written,
      );
      final count = written.value;
      if (status != EngineStatus.ok.code || count > capacity) {
        return (status: status, written: count, output: null);
      }
      return (
        status: status,
        written: count,
        output: Uint8List.fromList(response.asTypedList(count)),
      );
    } finally {
      if (request != null) malloc.free(request);
      if (response != null) malloc.free(response);
      if (written != null) malloc.free(written);
    }
  }

  @override
  int destroy(int handle) => _destroy(handle);

  static Pointer<Uint8> _copyIn(Uint8List bytes) {
    final pointer = malloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    pointer.asTypedList(bytes.length).setAll(0, bytes);
    return pointer;
  }
}
