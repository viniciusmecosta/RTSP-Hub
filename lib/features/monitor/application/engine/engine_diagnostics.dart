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
    this.adaptiveEnabled = false,
    this.adaptiveStep = EngineAdaptiveStep.none,
    this.adaptiveReason = EngineAdaptiveReason.none,
    this.suggestedPageSize,
  });

  final EngineMode requestedMode;
  final EngineMode effectiveMode;
  final EngineFallbackReason? fallbackReason;
  final EngineStatus? fallbackStatus;
  final int epoch;
  final bool recovery;
  final bool adaptiveEnabled;
  final EngineAdaptiveStep adaptiveStep;
  final EngineAdaptiveReason adaptiveReason;
  final int? suggestedPageSize;

  bool get fellBack =>
      requestedMode == EngineMode.rust && effectiveMode == EngineMode.legacy;

  bool get adaptiveActive => adaptiveStep != EngineAdaptiveStep.none;

  bool get defersThumbnails =>
      adaptiveStep.index >= EngineAdaptiveStep.deferAndSpace.index;

  bool get reducesHiddenSurfaces =>
      adaptiveStep.index >= EngineAdaptiveStep.reduceHidden.index;

  bool get prefersSubStream =>
      adaptiveStep.index >= EngineAdaptiveStep.preferSubStream.index;

  bool get suggestsSmallerPage =>
      adaptiveStep == EngineAdaptiveStep.suggestSmallerPage;

  MonitorEngineDiagnostics copyWith({
    EngineMode? requestedMode,
    EngineMode? effectiveMode,
    EngineFallbackReason? fallbackReason,
    EngineStatus? fallbackStatus,
    int? epoch,
    bool? recovery,
    bool? adaptiveEnabled,
    EngineAdaptiveStep? adaptiveStep,
    EngineAdaptiveReason? adaptiveReason,
    int? suggestedPageSize,
    bool clearSuggestedPageSize = false,
  }) => MonitorEngineDiagnostics(
    requestedMode: requestedMode ?? this.requestedMode,
    effectiveMode: effectiveMode ?? this.effectiveMode,
    fallbackReason: fallbackReason ?? this.fallbackReason,
    fallbackStatus: fallbackStatus ?? this.fallbackStatus,
    epoch: epoch ?? this.epoch,
    recovery: recovery ?? this.recovery,
    adaptiveEnabled: adaptiveEnabled ?? this.adaptiveEnabled,
    adaptiveStep: adaptiveStep ?? this.adaptiveStep,
    adaptiveReason: adaptiveReason ?? this.adaptiveReason,
    suggestedPageSize: clearSuggestedPageSize
        ? null
        : (suggestedPageSize ?? this.suggestedPageSize),
  );

  Map<String, Object?> toJson() => {
    'requested_mode': requestedMode.name,
    'effective_mode': effectiveMode.name,
    'fallback_reason': fallbackReason?.name,
    'fallback_status': fallbackStatus?.name,
    'epoch': epoch,
    'recovery': recovery,
    'adaptive_enabled': adaptiveEnabled,
    'adaptive_step': adaptiveStep.wire,
    'adaptive_reason': adaptiveReason.wire,
    'suggested_page_size': suggestedPageSize,
  };

  @override
  bool operator ==(Object other) =>
      other is MonitorEngineDiagnostics &&
      other.requestedMode == requestedMode &&
      other.effectiveMode == effectiveMode &&
      other.fallbackReason == fallbackReason &&
      other.fallbackStatus == fallbackStatus &&
      other.epoch == epoch &&
      other.recovery == recovery &&
      other.adaptiveEnabled == adaptiveEnabled &&
      other.adaptiveStep == adaptiveStep &&
      other.adaptiveReason == adaptiveReason &&
      other.suggestedPageSize == suggestedPageSize;

  @override
  int get hashCode => Object.hash(
    requestedMode,
    effectiveMode,
    fallbackReason,
    fallbackStatus,
    epoch,
    recovery,
    adaptiveEnabled,
    adaptiveStep,
    adaptiveReason,
    suggestedPageSize,
  );

  @override
  String toString() => 'MonitorEngineDiagnostics(${toJson()})';
}

abstract final class EngineAdaptiveLabels {
  static String stepLabel(EngineAdaptiveStep step) => switch (step) {
    EngineAdaptiveStep.none => 'Normal',
    EngineAdaptiveStep.deferAndSpace =>
      'Degrau 1 · Miniaturas adiadas e aberturas espaçadas',
    EngineAdaptiveStep.reduceHidden =>
      'Degrau 2 · Superfícies ocultas reduzidas',
    EngineAdaptiveStep.preferSubStream =>
      'Degrau 3 · Subfluxo preferido na grade automática',
    EngineAdaptiveStep.suggestSmallerPage =>
      'Degrau 4 · Menos câmeras por página sugerido',
  };

  static String reasonLabel(EngineAdaptiveReason reason) => switch (reason) {
    EngineAdaptiveReason.none => 'Sem pressão observada',
    EngineAdaptiveReason.frameDrops => 'Perdas de quadros acima de 3%',
    EngineAdaptiveReason.renderQueue =>
      'Fila de renderização acima de 2 intervalos',
    EngineAdaptiveReason.frameDropsAndRenderQueue =>
      'Perdas de quadros e fila de renderização elevadas',
  };

  static String summary(
    MonitorEngineDiagnostics diagnostics, {
    bool configured = true,
  }) {
    if (!diagnostics.adaptiveEnabled) {
      return configured ? 'Desligada pelo operador' : 'Desativada';
    }
    return [
      stepLabel(diagnostics.adaptiveStep),
      if (diagnostics.adaptiveActive) reasonLabel(diagnostics.adaptiveReason),
      if (diagnostics.suggestedPageSize case final suggested?)
        'Sugestão: $suggested câmeras por página',
    ].join(' · ');
  }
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
