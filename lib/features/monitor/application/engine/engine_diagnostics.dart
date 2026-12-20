import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/rtsp_failure_message.dart';
import 'bridge/engine_abi.dart';
import 'bridge/engine_envelope.dart';
import 'engine_flags.dart';

@immutable
final class MonitorEngineDiagnostics {
  const MonitorEngineDiagnostics({
    required this.requestedMode,
    required this.effectiveMode,
    this.fallbackReason,
    this.fallbackStatus,
    this.epoch = 0,
    this.recovery = false,
  });

  final EngineMode requestedMode;
  final EngineMode effectiveMode;
  final EngineFallbackReason? fallbackReason;
  final EngineStatus? fallbackStatus;
  final int epoch;
  final bool recovery;

  bool get fellBack =>
      requestedMode == EngineMode.rust && effectiveMode == EngineMode.legacy;

  MonitorEngineDiagnostics copyWith({
    EngineMode? requestedMode,
    EngineMode? effectiveMode,
    EngineFallbackReason? fallbackReason,
    EngineStatus? fallbackStatus,
    int? epoch,
    bool? recovery,
  }) => MonitorEngineDiagnostics(
    requestedMode: requestedMode ?? this.requestedMode,
    effectiveMode: effectiveMode ?? this.effectiveMode,
    fallbackReason: fallbackReason ?? this.fallbackReason,
    fallbackStatus: fallbackStatus ?? this.fallbackStatus,
    epoch: epoch ?? this.epoch,
    recovery: recovery ?? this.recovery,
  );

  Map<String, Object?> toJson() => {
    'requested_mode': requestedMode.name,
    'effective_mode': effectiveMode.name,
    'fallback_reason': fallbackReason?.name,
    'fallback_status': fallbackStatus?.name,
    'epoch': epoch,
    'recovery': recovery,
  };

  @override
  bool operator ==(Object other) =>
      other is MonitorEngineDiagnostics &&
      other.requestedMode == requestedMode &&
      other.effectiveMode == effectiveMode &&
      other.fallbackReason == fallbackReason &&
      other.fallbackStatus == fallbackStatus &&
      other.epoch == epoch &&
      other.recovery == recovery;

  @override
  int get hashCode => Object.hash(
    requestedMode,
    effectiveMode,
    fallbackReason,
    fallbackStatus,
    epoch,
    recovery,
  );

  @override
  String toString() => 'MonitorEngineDiagnostics(${toJson()})';
}

abstract final class EngineFailureMapper {
  static EngineFailureKind kindOf(Object failure) {
    final text = failure.toString().toLowerCase();
    bool has(List<String> needles) => needles.any(text.contains);
    if (failure is TimeoutException || has(['timed out', 'timeout'])) {
      return EngineFailureKind.timeout;
    }
    if (RtspFailureMessage.isAuthenticationFailure(failure)) {
      return EngineFailureKind.authentication;
    }
    if (has(['connection refused', 'actively refused'])) {
      return EngineFailureKind.connectionRefused;
    }
    if (has([
      'no route to host',
      'network is unreachable',
      'host is unreachable',
      'name or service not known',
    ])) {
      return EngineFailureKind.unreachable;
    }
    if (has(['404', 'not found'])) return EngineFailureKind.notFound;
    if (failure is FormatException ||
        has(['invalid character', 'invalid uri'])) {
      return EngineFailureKind.invalidAddress;
    }
    if (text.contains('unsupported codec')) {
      return EngineFailureKind.unsupportedCodec;
    }
    if (RtspFailureMessage.isDecodeError(failure)) {
      return EngineFailureKind.codecFailure;
    }
    return EngineFailureKind.unknown;
  }

  static bool isAuthenticationCause(EngineFailureCause cause) =>
      cause == EngineFailureCause.authentication ||
      cause == EngineFailureCause.missingSecret;

  static String messageFor(EngineFailureCause cause) => switch (cause) {
    EngineFailureCause.timeout ||
    EngineFailureCause.openTimeout ||
    EngineFailureCause.firstFrameTimeout => RtspFailureMessage.describe(
      TimeoutException(null),
    ),
    EngineFailureCause.authentication => RtspFailureMessage.describe('401'),
    EngineFailureCause.connectionRefused => RtspFailureMessage.describe(
      'connection refused',
    ),
    EngineFailureCause.unreachable => RtspFailureMessage.describe(
      'no route to host',
    ),
    EngineFailureCause.notFound => RtspFailureMessage.describe('404'),
    EngineFailureCause.invalidAddress => RtspFailureMessage.describe(
      const FormatException(),
    ),
    EngineFailureCause.unsupportedCodec ||
    EngineFailureCause.codecFailure ||
    EngineFailureCause.malformedStream => RtspFailureMessage.describe('codec'),
    EngineFailureCause.stalled =>
      'O vídeo parou de responder. Tentando restabelecer a conexão.',
    EngineFailureCause.latencyResync => 'Atualizando a imagem para o ao vivo.',
    EngineFailureCause.missingSecret => 'As credenciais da câmera não estão disponíveis no cofre. Confira as credenciais e tente novamente.',
    EngineFailureCause.missingConfig => 'A configuração desta câmera não está disponível. Revise o cadastro e tente novamente.',
    EngineFailureCause.closeTimeout => 'O encerramento do vídeo anterior excedeu o prazo. Reinicie o monitor para recuperar a câmera.',
    EngineFailureCause.effectRejected ||
    EngineFailureCause.generationExhausted ||
    EngineFailureCause.unknown => RtspFailureMessage.describe(''),
  };
}
