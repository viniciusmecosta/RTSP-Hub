import 'dart:typed_data';

import 'engine_abi.dart';
import 'engine_envelope.dart';

typedef EngineNativeFactory = EngineNative Function();

typedef EngineCreateResult = ({int status, int handle});
typedef EngineStepResult = ({int status, int written, Uint8List? output});

abstract interface class EngineNative {
  int abiVersion();
  EngineCreateResult create(Uint8List config);
  EngineStepResult step(int handle, Uint8List input, int capacity);
  int destroy(int handle);
}

sealed class EngineWorkerReply {
  const EngineWorkerReply();
}

final class EngineWorkerReady extends EngineWorkerReply {
  const EngineWorkerReady();
}

final class EngineWorkerOutput extends EngineWorkerReply {
  const EngineWorkerOutput(this.output);

  final EngineStepOutput output;
}

final class EngineWorkerFailure extends EngineWorkerReply {
  const EngineWorkerFailure(this.reason, [this.status]);

  final EngineFallbackReason reason;
  final EngineStatus? status;
}

final class EngineWorkerCore {
  EngineWorkerCore(this._factory);

  final EngineNativeFactory _factory;
  EngineNative? _native;
  int? _handle;
  bool _broken = false;

  bool get live => _handle != null && !_broken;

  EngineWorkerReply start(Uint8List config) {
    if (_native != null) {
      return const EngineWorkerFailure(
        EngineFallbackReason.createFailed,
        EngineStatus.busy,
      );
    }
    final EngineNative native;
    try {
      native = _factory();
    } on EngineUnavailableException catch (error) {
      return EngineWorkerFailure(error.reason);
    } on Object {
      return const EngineWorkerFailure(EngineFallbackReason.libraryMissing);
    }
    _native = native;
    try {
      if (native.abiVersion() != engineAbiVersion) {
        _broken = true;
        return const EngineWorkerFailure(
          EngineFallbackReason.abiMismatch,
          EngineStatus.version,
        );
      }
      final created = native.create(config);
      final status = EngineStatus.fromCode(created.status);
      if (status != EngineStatus.ok || created.handle == 0) {
        _broken = true;
        return EngineWorkerFailure(
          EngineFallbackReason.createFailed,
          status == EngineStatus.ok ? EngineStatus.invalidId : status,
        );
      }
      _handle = created.handle;
      return const EngineWorkerReady();
    } on Object {
      _broken = true;
      return const EngineWorkerFailure(
        EngineFallbackReason.createFailed,
        EngineStatus.unavailable,
      );
    }
  }

  EngineWorkerReply step(Uint8List input) {
    final native = _native;
    final handle = _handle;
    if (native == null || handle == null || _broken) {
      return const EngineWorkerFailure(
        EngineFallbackReason.stepFailed,
        EngineStatus.invalidId,
      );
    }
    try {
      var capacity = EngineLimits.initialOutputCapacity;
      for (var attempt = 0; attempt < 2; attempt++) {
        final result = native.step(handle, input, capacity);
        final status = EngineStatus.fromCode(result.status);
        if (status == EngineStatus.capacity &&
            attempt == 0 &&
            result.written > capacity &&
            result.written <= EngineLimits.maxBatchBytes) {
          capacity = result.written;
          continue;
        }
        if (status != EngineStatus.ok) {
          _broken = true;
          return EngineWorkerFailure(EngineFallbackReason.stepFailed, status);
        }
        final output = result.output;
        if (output == null || output.length != result.written) {
          _broken = true;
          return const EngineWorkerFailure(
            EngineFallbackReason.invalidResponse,
          );
        }
        return EngineWorkerOutput(EngineStepOutput.decode(output));
      }
      _broken = true;
      return const EngineWorkerFailure(
        EngineFallbackReason.stepFailed,
        EngineStatus.capacity,
      );
    } on EngineFormatException catch (error) {
      _broken = true;
      return EngineWorkerFailure(
        EngineFallbackReason.invalidResponse,
        error.status,
      );
    } on Object {
      _broken = true;
      return const EngineWorkerFailure(
        EngineFallbackReason.stepFailed,
        EngineStatus.unavailable,
      );
    }
  }

  void stop() {
    final native = _native;
    final handle = _handle;
    _handle = null;
    _broken = true;
    if (native == null || handle == null) return;
    try {
      native.destroy(handle);
    } on Object {
      return;
    }
  }
}
