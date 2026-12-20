const int engineAbiVersion = 1;
const int engineEnvelopeVersion = 1;

abstract final class EngineLimits {
  static const int maxEventsPerBatch = 64;
  static const int maxBatchBytes = 256 * 1024;
  static const int maxSlots = 256;
  static const int maxSessions = 256;
  static const int maxEffects = 1024;
  static const int maxDimension = 65535;
  static const int maxCount = 0xFFFFFFFF;
  static const int maxSafeInteger = 9007199254740991;
  static const int pendingEvents = 128;
  static const int controlReserve = 32;
  static const int initialOutputCapacity = 16 * 1024;
}

enum EngineStatus {
  ok(0),
  version(1),
  format(2),
  limit(3),
  invalidId(4),
  capacity(5),
  internal(6),
  busy(7),
  unavailable(-1);

  const EngineStatus(this.code);

  final int code;

  static EngineStatus fromCode(int code) {
    for (final status in values) {
      if (status != unavailable && status.code == code) return status;
    }
    return unavailable;
  }
}

enum EngineFallbackReason {
  unsupportedPlatform,
  libraryMissing,
  abiMismatch,
  createFailed,
  stepFailed,
  invalidResponse,
  staleResponse,
  timeout,
  isolateLost,
  queueOverflow,
  batchTooLarge,
}

final class EngineFormatException implements Exception {
  const EngineFormatException(this.status, this.field);

  final EngineStatus status;
  final String field;

  @override
  String toString() => 'EngineFormatException(${status.name}, $field)';
}

final class EngineUnavailableException implements Exception {
  const EngineUnavailableException(this.reason);

  final EngineFallbackReason reason;

  @override
  String toString() => 'EngineUnavailableException(${reason.name})';
}
