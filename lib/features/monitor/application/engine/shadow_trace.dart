import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../domain/reconnect_policy.dart';
import '../../domain/rtsp_failure_message.dart';
import 'bridge/engine_envelope.dart';

enum ShadowSide { legacy, rust }

enum ShadowAction {
  open,
  ready,
  close,
  retry,
  fail,
  budget,
  texture,
  probe,
  stuck,
}

enum ShadowCause {
  none,
  main,
  sub,
  intent,
  timeout,
  authentication,
  refused,
  unreachable,
  notFound,
  invalidAddress,
  codec,
  stalled,
  latency,
  unknown,
  internal,
  nonRef,
  normal,
  native,
  sized,
}

enum ShadowDivergenceKind {
  unexpected(expected: false, reason: 'divergência sem classificação'),
  permanentErrorAfterResume(
    expected: true,
    reason:
        'o núcleo mantém o erro permanente após a retomada até nova revisão; '
        'o legado tenta abrir de novo',
  ),
  healthEverySample(
    expected: true,
    reason:
        'o núcleo sonda e avalia a saúde em toda amostra; o legado pula a '
        'avaliação enquanto reproduz com progresso',
  ),
  queueAging(
    expected: true,
    reason:
        'o núcleo envelhece pedidos na fila e pode admitir um pedido antigo '
        'antes do foco; o legado segue a prioridade estrita',
  ),
  closeWithoutConfirmation(
    expected: true,
    reason:
        'sem confirmação de fechamento no prazo o núcleo marca a sessão como '
        'presa e não reabre; o legado não tem esse estado',
  ),
  queueCap(
    expected: true,
    reason:
        'a fila do coordenador do núcleo recusa pedidos acima de 1024; a do '
        'legado não tem teto',
  ),
  fitTypedError(
    expected: true,
    reason:
        'o ajuste de textura do núcleo devolve erro tipado onde o legado '
        'devolve nulo; ambos resultam na resolução nativa',
  ),
  retryJitterRace(
    expected: false,
    registered: true,
    reason:
        'o atraso de reconexão do legado usa sorteio não reproduzível; uma '
        'mudança de intenção entre as duas reconexões deixa a tentativa só '
        'de um lado',
  ),
  timerPhaseSkew(
    expected: false,
    registered: true,
    reason:
        'o espaçamento de admissão e o jitter de reconexão deslocam a fase '
        'dos temporizadores entre legado e núcleo; uma mudança de intenção, '
        'foco ou tamanho nessa janela afeta só um dos lados',
  ),
  failureCountAfterExplicitRetry(
    expected: false,
    registered: true,
    reason:
        'a nova tentativa explícita em erro ou reconexão zera a contagem de '
        'falhas no núcleo; o legado mantém a contagem e alonga o intervalo',
  );

  const ShadowDivergenceKind({
    required this.expected,
    required this.reason,
    this.registered = false,
  });

  final bool expected;
  final bool registered;
  final String reason;

  bool get classified => expected || registered;
}

@immutable
final class ShadowDecision {
  const ShadowDecision({
    required this.session,
    required this.attempt,
    required this.action,
    this.cause = ShadowCause.none,
    this.deadlineMs,
    this.value,
    this.width,
    this.height,
    this.atMs,
  });

  final int session;
  final int attempt;
  final ShadowAction action;
  final ShadowCause cause;
  final int? deadlineMs;
  final int? value;
  final int? width;
  final int? height;
  final int? atMs;

  ShadowDecision at(int milliseconds) => ShadowDecision(
    session: session,
    attempt: attempt,
    action: action,
    cause: cause,
    deadlineMs: deadlineMs,
    value: value,
    width: width,
    height: height,
    atMs: milliseconds,
  );

  bool sameAs(ShadowDecision other) =>
      action == other.action &&
      cause == other.cause &&
      deadlineMs == other.deadlineMs &&
      value == other.value &&
      _sameSize(other);

  bool _sameSize(ShadowDecision other) {
    if (action != ShadowAction.texture) {
      return width == other.width && height == other.height;
    }
    final w = width, h = height, ow = other.width, oh = other.height;
    if (w == null || h == null || ow == null || oh == null) {
      return w == ow && h == oh;
    }
    return (w - ow).abs() <= w * 0.1 && (h - oh).abs() <= h * 0.1;
  }

  Map<String, Object?> toJson() => {
    'session': session,
    'attempt': attempt,
    'action': action.name,
    'cause': cause.name,
    'deadline_ms': deadlineMs,
    'value': value,
    'width': width,
    'height': height,
    'at_ms': atMs,
  };

  @override
  bool operator ==(Object other) =>
      other is ShadowDecision &&
      other.session == session &&
      other.attempt == attempt &&
      other.action == action &&
      other.cause == cause &&
      other.deadlineMs == deadlineMs &&
      other.value == value &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(
    session,
    attempt,
    action,
    cause,
    deadlineMs,
    value,
    width,
    height,
  );

  @override
  String toString() => 'ShadowDecision(${toJson()})';
}

@immutable
final class ShadowDivergence {
  const ShadowDivergence({
    required this.session,
    required this.attempt,
    required this.action,
    required this.kind,
    this.legacy,
    this.rust,
    this.legacyCount,
    this.rustCount,
  });

  final int session;
  final int attempt;
  final ShadowAction action;
  final ShadowDivergenceKind kind;
  final ShadowDecision? legacy;
  final ShadowDecision? rust;
  final int? legacyCount;
  final int? rustCount;

  bool get expected => kind.expected;

  Map<String, Object?> toJson() => {
    'kind': 'shadow_divergence',
    'class': kind.name,
    'expected': kind.expected,
    'registered': kind.registered,
    'session': session,
    'attempt': attempt,
    'action': action.name,
    'legacy': legacy?.toJson(),
    'rust': rust?.toJson(),
    'legacy_count': legacyCount,
    'rust_count': rustCount,
  };

  @override
  String toString() => 'ShadowDivergence(${toJson()})';
}

@immutable
final class ShadowHints {
  const ShadowHints({
    this.agedAdmission = false,
    this.queueSaturated = false,
    this.fitError = false,
    this.explicitRetryReset = false,
  });

  final bool agedAdmission;
  final bool queueSaturated;
  final bool fitError;
  final bool explicitRetryReset;

  ShadowHints merge(ShadowHints other) => ShadowHints(
    agedAdmission: agedAdmission || other.agedAdmission,
    queueSaturated: queueSaturated || other.queueSaturated,
    fitError: fitError || other.fitError,
    explicitRetryReset: explicitRetryReset || other.explicitRetryReset,
  );
}

final class ShadowAttemptTrace {
  final legacy = <ShadowDecision>[];
  final rust = <ShadowDecision>[];
  ShadowHints hints = const ShadowHints();

  bool settled(ShadowSide side) => _terminal(_of(side));

  List<ShadowDecision> _of(ShadowSide side) =>
      side == ShadowSide.legacy ? legacy : rust;

  static bool _terminal(List<ShadowDecision> decisions) =>
      decisions.any((decision) => decision.action == ShadowAction.close);
}

abstract final class ShadowTrace {
  static const singular = {
    ShadowAction.open,
    ShadowAction.ready,
    ShadowAction.close,
    ShadowAction.retry,
    ShadowAction.fail,
    ShadowAction.stuck,
  };

  static int roundDeadline(int milliseconds) =>
      ((milliseconds + 50) ~/ 100) * 100;

  static final Set<int> _retryBands = {
    for (var failures = 1; failures <= 32; failures++)
      ReconnectPolicy.delayFor(failures).inMilliseconds,
  };

  static bool isValidRetryBand(int? delayMs) =>
      delayMs != null && _retryBands.contains(delayMs);

  static int retryBand(int delayMs) {
    for (var failures = 1; failures <= 32; failures++) {
      final low = ReconnectPolicy.delayFor(failures).inMilliseconds;
      final high = ReconnectPolicy.delayFor(
        failures,
        jitterFactor: 1,
      ).inMilliseconds;
      if (delayMs >= low - 100 && delayMs <= high + 100) return low;
    }
    return ((delayMs + 500) ~/ 1000) * 1000;
  }

  static List<ShadowDivergence> compareAttempt({
    required int session,
    required int attempt,
    required ShadowAttemptTrace trace,
    List<ShadowAttemptTrace> history = const [],
    bool? failedSinceReady,
  }) {
    final found = <ShadowDivergence>[];
    final previous = history.isEmpty ? null : history.last;
    final kindForMissingRust = _missingRustAttempt(trace, previous)
        ? ShadowDivergenceKind.permanentErrorAfterResume
        : null;
    final afterPermanent = failedSinceReady ?? _failedSinceReady(history);
    final race = _retryRace(trace, previous);
    final kindForMissingLegacy = race && trace.legacy.isEmpty
        ? ShadowDivergenceKind.retryJitterRace
        : null;
    final missingRust =
        kindForMissingRust ??
        (race && trace.rust.isEmpty
            ? ShadowDivergenceKind.retryJitterRace
            : null);
    final legacyKept = _withoutSuperseded(trace.legacy);
    final rustKept = _withoutSuperseded(trace.rust);
    final closeRace = _closePhaseSkew(legacyKept, rustKept);
    for (final action in ShadowAction.values) {
      final legacy = [
        for (final d in legacyKept)
          if (d.action == action) d,
      ];
      final rust = [
        for (final d in rustKept)
          if (d.action == action) d,
      ];
      if (legacy.isEmpty && rust.isEmpty) continue;
      if (action == ShadowAction.probe) {
        if (legacy.length != rust.length) {
          found.add(
            ShadowDivergence(
              session: session,
              attempt: attempt,
              action: action,
              kind: ShadowDivergenceKind.healthEverySample,
              legacyCount: legacy.length,
              rustCount: rust.length,
            ),
          );
        }
        continue;
      }
      if (singular.contains(action)) {
        final l = legacy.isEmpty ? null : legacy.first;
        final r = rust.isEmpty ? null : rust.first;
        if (legacy.length > 1 || rust.length > 1) {
          found.add(
            ShadowDivergence(
              session: session,
              attempt: attempt,
              action: action,
              legacy: l,
              rust: r,
              legacyCount: legacy.length,
              rustCount: rust.length,
              kind: ShadowDivergenceKind.unexpected,
            ),
          );
          continue;
        }
        if (l != null && r != null && l.sameAs(r)) continue;
        final skewClose =
            closeRace != null &&
            (action == ShadowAction.close ||
                (action == ShadowAction.retry &&
                    _retryMatchesCloseSkew(closeRace, l, r)));
        found.add(
          ShadowDivergence(
            session: session,
            attempt: attempt,
            action: action,
            legacy: l,
            rust: r,
            kind: skewClose
                ? ShadowDivergenceKind.timerPhaseSkew
                : classify(
                    action: action,
                    legacy: l,
                    rust: r,
                    hints: trace.hints,
                    missingRust: missingRust,
                    missingLegacy: kindForMissingLegacy,
                    afterPermanent: afterPermanent,
                  ),
          ),
        );
        continue;
      }
      final l = _compress(legacy);
      final r = _compress(rust);
      final skewEdge = _edgePhaseSkew(action, l, r, legacyKept, rustKept);
      final length = l.length > r.length ? l.length : r.length;
      for (var index = 0; index < length; index++) {
        final a = index < l.length ? l[index] : null;
        final b = index < r.length ? r[index] : null;
        if (a != null && b != null && a.sameAs(b)) continue;
        found.add(
          ShadowDivergence(
            session: session,
            attempt: attempt,
            action: action,
            legacy: a,
            rust: b,
            kind: skewEdge
                ? ShadowDivergenceKind.timerPhaseSkew
                : classify(
                    action: action,
                    legacy: a,
                    rust: b,
                    hints: trace.hints,
                    missingRust: missingRust,
                    missingLegacy: kindForMissingLegacy,
                  ),
          ),
        );
        break;
      }
    }
    return found;
  }

  static ShadowDivergenceKind classify({
    required ShadowAction action,
    required ShadowDecision? legacy,
    required ShadowDecision? rust,
    ShadowHints hints = const ShadowHints(),
    ShadowDivergenceKind? missingRust,
    ShadowDivergenceKind? missingLegacy,
    bool afterPermanent = false,
  }) {
    if (action == ShadowAction.probe) {
      return ShadowDivergenceKind.healthEverySample;
    }
    if (action == ShadowAction.stuck && legacy == null && rust != null) {
      return ShadowDivergenceKind.closeWithoutConfirmation;
    }
    if (rust == null && missingRust != null) return missingRust;
    if (legacy == null && missingLegacy != null) return missingLegacy;
    if (action == ShadowAction.retry &&
        (hints.explicitRetryReset || afterPermanent) &&
        legacy != null &&
        rust != null &&
        legacy.cause == rust.cause &&
        isValidRetryBand(legacy.deadlineMs) &&
        isValidRetryBand(rust.deadlineMs) &&
        rust.deadlineMs! < legacy.deadlineMs!) {
      return ShadowDivergenceKind.failureCountAfterExplicitRetry;
    }
    if (action == ShadowAction.open && rust == null && hints.queueSaturated) {
      return ShadowDivergenceKind.queueCap;
    }
    if (action == ShadowAction.open &&
        hints.agedAdmission &&
        rust != null &&
        (legacy == null || legacy.sameAs(rust))) {
      return ShadowDivergenceKind.queueAging;
    }
    if (action == ShadowAction.texture && hints.fitError) {
      final native =
          (legacy == null || legacy.cause == ShadowCause.native) &&
          (rust == null || rust.cause == ShadowCause.native);
      if (native) return ShadowDivergenceKind.fitTypedError;
    }
    return ShadowDivergenceKind.unexpected;
  }

  static bool _missingRustAttempt(
    ShadowAttemptTrace trace,
    ShadowAttemptTrace? previous,
  ) {
    if (previous == null || trace.rust.isNotEmpty || trace.legacy.isEmpty) {
      return false;
    }
    bool failed(List<ShadowDecision> decisions) =>
        decisions.any((d) => d.action == ShadowAction.fail);
    return failed(previous.legacy) && failed(previous.rust);
  }

  static const _supersedable = {
    ShadowAction.budget,
    ShadowAction.texture,
    ShadowAction.probe,
  };

  static List<ShadowDecision> _withoutSuperseded(
    List<ShadowDecision> decisions,
  ) {
    final close = decisions
        .where((d) => d.action == ShadowAction.close)
        .firstOrNull
        ?.atMs;
    if (close == null) return decisions;
    return [
      for (final d in decisions)
        if (!_supersedable.contains(d.action) || d.atMs != close) d,
    ];
  }

  static const admissionHorizonMs = 2000;
  static const healthIntervalMs = 5000;

  static ShadowDecision? _firstAction(
    List<ShadowDecision> decisions,
    ShadowAction action,
  ) => decisions.where((d) => d.action == action).firstOrNull;

  static bool _isTimerCause(ShadowCause cause) =>
      cause == ShadowCause.timeout || cause == ShadowCause.stalled;

  static ({bool legacyTimed, ShadowDecision timerClose})? _closePhaseSkew(
    List<ShadowDecision> legacy,
    List<ShadowDecision> rust,
  ) {
    final lOpen = _firstAction(legacy, ShadowAction.open)?.atMs;
    final rOpen = _firstAction(rust, ShadowAction.open)?.atMs;
    final lClose = _firstAction(legacy, ShadowAction.close);
    final rClose = _firstAction(rust, ShadowAction.close);
    if (lOpen == null ||
        rOpen == null ||
        lOpen == rOpen ||
        lClose == null ||
        rClose == null ||
        lClose.atMs == null ||
        rClose.atMs == null) {
      return null;
    }
    final bool legacyTimed;
    if (_isTimerCause(lClose.cause) && rClose.cause == ShadowCause.intent) {
      legacyTimed = true;
    } else if (_isTimerCause(rClose.cause) &&
        lClose.cause == ShadowCause.intent) {
      legacyTimed = false;
    } else {
      return null;
    }
    final timerClose = legacyTimed ? lClose : rClose;
    final intentClose = legacyTimed ? rClose : lClose;
    final timerOpen = legacyTimed ? lOpen : rOpen;
    final intentOpen = legacyTimed ? rOpen : lOpen;
    final gap = intentClose.atMs! - timerClose.atMs!;
    if (gap <= 0) return null;
    if (timerClose.cause == ShadowCause.timeout) {
      if (timerOpen < intentOpen && gap <= intentOpen - timerOpen) {
        return (legacyTimed: legacyTimed, timerClose: timerClose);
      }
      return null;
    }
    final timerSide = legacyTimed ? legacy : rust;
    final intentSide = legacyTimed ? rust : legacy;
    final timerReady = _firstAction(timerSide, ShadowAction.ready)?.atMs;
    final intentReady = _firstAction(intentSide, ShadowAction.ready)?.atMs;
    if (timerReady == null || intentReady == null) return null;
    final timerBase = legacyTimed ? timerOpen : timerReady;
    if (timerClose.atMs! < timerBase + healthIntervalMs) return null;
    final intentBase = legacyTimed ? intentReady : intentOpen;
    final elapsed = timerClose.atMs! - intentBase;
    final nextIntentTick = elapsed < healthIntervalMs
        ? intentBase + healthIntervalMs
        : intentBase + ((elapsed ~/ healthIntervalMs) + 1) * healthIntervalMs;
    if (gap < healthIntervalMs && intentClose.atMs! <= nextIntentTick) {
      return (legacyTimed: legacyTimed, timerClose: timerClose);
    }
    return null;
  }

  static bool _retryMatchesCloseSkew(
    ({bool legacyTimed, ShadowDecision timerClose}) skew,
    ShadowDecision? legacy,
    ShadowDecision? rust,
  ) {
    final timerRetry = skew.legacyTimed ? legacy : rust;
    final intentRetry = skew.legacyTimed ? rust : legacy;
    return intentRetry == null &&
        timerRetry != null &&
        timerRetry.cause == skew.timerClose.cause &&
        timerRetry.atMs == skew.timerClose.atMs &&
        isValidRetryBand(timerRetry.deadlineMs);
  }

  static bool _edgePhaseSkew(
    ShadowAction action,
    List<ShadowDecision> legacy,
    List<ShadowDecision> rust,
    List<ShadowDecision> legacyAll,
    List<ShadowDecision> rustAll,
  ) {
    if (action != ShadowAction.budget && action != ShadowAction.texture) {
      return false;
    }
    final lOpen = _firstAction(legacyAll, ShadowAction.open)?.atMs;
    final rOpen = _firstAction(rustAll, ShadowAction.open)?.atMs;
    if (lOpen == null || rOpen == null || lOpen == rOpen) return false;
    final openCeiling = max(lOpen, rOpen);
    final lClose = _firstAction(legacyAll, ShadowAction.close);
    final rClose = _firstAction(rustAll, ShadowAction.close);
    final timerSkewClose =
        lClose != null &&
        rClose != null &&
        lClose.cause == rClose.cause &&
        _isTimerCause(lClose.cause) &&
        lClose.atMs != null &&
        rClose.atMs != null &&
        lClose.atMs != rClose.atMs;
    final closeFloor = timerSkewClose ? min(lClose.atMs!, rClose.atMs!) : null;
    List<ShadowDecision> trim(
      List<ShadowDecision> list,
      int openAt,
      int? closeAt,
    ) {
      var start = 0;
      if (action == ShadowAction.budget && openAt < openCeiling) {
        while (start + 1 < list.length &&
            list[start].atMs != null &&
            list[start].atMs! < openCeiling &&
            list[start + 1].atMs != null &&
            list[start + 1].atMs! <= openCeiling) {
          start++;
        }
      }
      var end = list.length;
      if (closeFloor != null && closeAt != null && closeAt > closeFloor) {
        while (end > start &&
            list[end - 1].atMs != null &&
            list[end - 1].atMs! > closeFloor) {
          end--;
        }
      }
      return list.sublist(start, end);
    }

    final trimmedL = trim(legacy, lOpen, lClose?.atMs);
    final trimmedR = trim(rust, rOpen, rClose?.atMs);
    if (trimmedL.length != trimmedR.length) return false;
    for (var i = 0; i < trimmedL.length; i++) {
      if (!trimmedL[i].sameAs(trimmedR[i])) return false;
    }
    return true;
  }

  static bool _retryRace(
    ShadowAttemptTrace trace,
    ShadowAttemptTrace? previous,
  ) {
    if (previous == null || trace.legacy.isEmpty == trace.rust.isEmpty) {
      return false;
    }
    final present = trace.legacy.isEmpty ? trace.rust : trace.legacy;
    final absentBefore = trace.legacy.isEmpty ? previous.legacy : previous.rust;
    final presentBefore = trace.legacy.isEmpty
        ? previous.rust
        : previous.legacy;
    final presentOpens = [
      for (final d in present)
        if (d.action == ShadowAction.open) d,
    ];
    final presentCloses = [
      for (final d in present)
        if (d.action == ShadowAction.close) d,
    ];
    if (presentOpens.length != 1 || presentCloses.length != 1) return false;
    final retry = _firstAction(absentBefore, ShadowAction.retry);
    final own = _firstAction(presentBefore, ShadowAction.retry);
    final absentClosed = _firstAction(absentBefore, ShadowAction.close)?.atMs;
    final presentClosedBefore = _firstAction(
      presentBefore,
      ShadowAction.close,
    )?.atMs;
    final openAt = presentOpens.single.atMs;
    final closeAt = presentCloses.single.atMs;
    final absentBand = retry?.deadlineMs;
    final ownBand = own?.deadlineMs;
    if (retry == null ||
        own == null ||
        own.cause != retry.cause ||
        absentClosed == null ||
        presentClosedBefore == null ||
        openAt == null ||
        closeAt == null ||
        !isValidRetryBand(absentBand) ||
        !isValidRetryBand(ownBand)) {
      return false;
    }
    final jitter = min(1500, absentBand! ~/ 5);
    final ceiling = absentClosed + absentBand + jitter + admissionHorizonMs;
    final floor = presentClosedBefore + ownBand! - 100;
    return openAt >= floor &&
        openAt <= ceiling &&
        closeAt >= openAt &&
        closeAt <= ceiling;
  }

  static bool _failedSinceReady(List<ShadowAttemptTrace> history) {
    bool has(List<ShadowDecision> decisions, ShadowAction action) =>
        decisions.any((d) => d.action == action);
    for (final trace in history.reversed) {
      if (has(trace.legacy, ShadowAction.ready) ||
          has(trace.rust, ShadowAction.ready)) {
        return false;
      }
      if (has(trace.legacy, ShadowAction.fail) &&
          has(trace.rust, ShadowAction.fail)) {
        return true;
      }
    }
    return false;
  }

  static List<ShadowDecision> _compress(List<ShadowDecision> decisions) {
    final result = <ShadowDecision>[];
    for (final decision in decisions) {
      if (result.isNotEmpty && result.last.sameAs(decision)) continue;
      result.add(decision);
    }
    return result;
  }

  static ShadowCause causeOfEngine(EngineFailureCause? cause) =>
      switch (cause) {
        null => ShadowCause.intent,
        EngineFailureCause.timeout ||
        EngineFailureCause.openTimeout ||
        EngineFailureCause.firstFrameTimeout => ShadowCause.timeout,
        EngineFailureCause.authentication => ShadowCause.authentication,
        EngineFailureCause.connectionRefused => ShadowCause.refused,
        EngineFailureCause.unreachable => ShadowCause.unreachable,
        EngineFailureCause.notFound => ShadowCause.notFound,
        EngineFailureCause.invalidAddress => ShadowCause.invalidAddress,
        EngineFailureCause.unsupportedCodec ||
        EngineFailureCause.codecFailure ||
        EngineFailureCause.malformedStream => ShadowCause.codec,
        EngineFailureCause.stalled => ShadowCause.stalled,
        EngineFailureCause.latencyResync => ShadowCause.latency,
        EngineFailureCause.unknown => ShadowCause.unknown,
        EngineFailureCause.missingSecret ||
        EngineFailureCause.missingConfig ||
        EngineFailureCause.effectRejected ||
        EngineFailureCause.generationExhausted ||
        EngineFailureCause.closeTimeout => ShadowCause.internal,
      };

  static const stallMessage =
      'O vídeo parou de responder. Tentando restabelecer a conexão.';
  static const latencyMessage = 'Atualizando a imagem para o ao vivo.';

  static final Map<String, ShadowCause> _legacyMessages = {
    RtspFailureMessage.describe(TimeoutException(null)): ShadowCause.timeout,
    RtspFailureMessage.describe('401'): ShadowCause.authentication,
    RtspFailureMessage.describe('connection refused'): ShadowCause.refused,
    RtspFailureMessage.describe('no route to host'): ShadowCause.unreachable,
    RtspFailureMessage.describe('404'): ShadowCause.notFound,
    RtspFailureMessage.describe(const FormatException()):
        ShadowCause.invalidAddress,
    RtspFailureMessage.describe('codec'): ShadowCause.codec,
    RtspFailureMessage.describe(''): ShadowCause.unknown,
    stallMessage: ShadowCause.stalled,
    latencyMessage: ShadowCause.latency,
  };

  static ShadowCause causeOfLegacy(String? message) => message == null
      ? ShadowCause.intent
      : _legacyMessages[message] ?? ShadowCause.unknown;

  static EngineFailureKind failureKind(Object failure) {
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

  static bool isDecodeKind(EngineFailureKind kind) => switch (kind) {
    EngineFailureKind.unsupportedCodec ||
    EngineFailureKind.codecFailure ||
    EngineFailureKind.malformedStream => true,
    _ => false,
  };
}
