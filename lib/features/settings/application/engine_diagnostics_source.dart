import 'package:flutter/foundation.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../../monitor/application/diagnostics/session_metrics.dart';
import '../../monitor/application/engine/bridge/engine_abi.dart';
import '../../monitor/application/engine/engine_diagnostics.dart';
import '../../monitor/application/engine/engine_flags.dart';
import '../../monitor/application/engine/monitor_controller.dart';

@immutable
final class MonitorMetricsSample {
  const MonitorMetricsSample({
    this.engine,
    this.sessions = const MetricUnavailable(),
    this.decoder = const MetricUnavailable(),
    this.renderer = const MetricUnavailable(),
    this.fpsNominal = const MetricUnavailable(),
    this.fpsObserved = const MetricUnavailable(),
    this.reconnecting = const MetricUnavailable(),
    this.droppedFrames = const MetricUnavailable(),
    this.openingConnections = const MetricUnavailable(),
    this.queuedOpens = const MetricUnavailable(),
    this.adaptation = const MetricUnavailable(),
  });

  factory MonitorMetricsSample.aggregate({
    MonitorEngineDiagnostics? engine,
    required List<String?> hardwareDecoders,
    required List<double?> nominalFps,
    required List<int?> droppedFrames,
    required int sessions,
    required int reconnecting,
    int? openingConnections,
    int? queuedOpens,
    String? renderer,
    String? adaptation,
  }) {
    final decoders = [
      for (final decoder in hardwareDecoders)
        if (decoder != null && decoder.trim().isNotEmpty) decoder.trim(),
    ];
    final software = decoders.where((decoder) => decoder == 'no').length;
    final hardware = decoders.where((decoder) => decoder != 'no').toSet();
    final decoder = decoders.isEmpty
        ? const MetricUnavailable<String>()
        : software == decoders.length
        ? const MetricKnown('CPU')
        : software == 0
        ? MetricKnown('GPU (${(hardware.toList()..sort()).join(', ')})')
        : MetricKnown(
            'Misto: ${decoders.length - software} em GPU, $software em CPU',
          );
    final fps = [
      for (final value in nominalFps)
        if (value != null && value.isFinite && value > 0) value,
    ];
    final dropped = [
      for (final value in droppedFrames)
        if (value != null && value >= 0) value,
    ];
    final resolvedAdaptation =
        adaptation ??
        (engine != null &&
                engine.effectiveMode == EngineMode.rust &&
                engine.adaptiveEnabled
            ? EngineAdaptiveLabels.summary(engine)
            : null);
    return MonitorMetricsSample(
      engine: engine,
      sessions: MetricKnown(sessions),
      decoder: decoder,
      renderer: renderer == null
          ? const MetricUnavailable()
          : MetricKnown(renderer),
      fpsNominal: fps.isEmpty
          ? const MetricUnavailable()
          : MetricKnown(fps.reduce((a, b) => a + b) / fps.length),
      reconnecting: MetricKnown(reconnecting),
      droppedFrames: dropped.isEmpty
          ? const MetricUnavailable()
          : MetricKnown(dropped.reduce((a, b) => a + b)),
      openingConnections: openingConnections == null
          ? const MetricUnavailable()
          : MetricKnown(openingConnections),
      queuedOpens: queuedOpens == null
          ? const MetricUnavailable()
          : MetricKnown(queuedOpens),
      adaptation: resolvedAdaptation == null
          ? const MetricUnavailable()
          : MetricKnown(resolvedAdaptation),
    );
  }

  final MonitorEngineDiagnostics? engine;
  final MetricValue<int> sessions;
  final MetricValue<String> decoder;
  final MetricValue<String> renderer;
  final MetricValue<double> fpsNominal;
  final MetricValue<double> fpsObserved;
  final MetricValue<int> reconnecting;
  final MetricValue<int> droppedFrames;
  final MetricValue<int> openingConnections;
  final MetricValue<int> queuedOpens;
  final MetricValue<String> adaptation;
}

@immutable
final class EngineDiagnosticsSnapshot {
  const EngineDiagnosticsSnapshot({
    required this.requestedMode,
    required this.effectiveMode,
    required this.fallbackReason,
    required this.flags,
    required this.live,
    required this.sample,
  });

  final EngineMode requestedMode;
  final MetricValue<EngineMode> effectiveMode;
  final EngineFallbackReason? fallbackReason;
  final EngineFlags flags;
  final bool live;
  final MonitorMetricsSample sample;
}

abstract interface class EngineDiagnosticsSource {
  Future<EngineDiagnosticsSnapshot> read();
}

class EngineDiagnosticsFeed {
  static final EngineDiagnosticsFeed instance = EngineDiagnosticsFeed();

  Object? _token;
  MonitorMetricsSample Function()? _peek;
  Future<void> Function()? _refresh;
  MonitorMetricsSample? _last;

  bool get attached => _token != null;

  Object attach({
    required MonitorMetricsSample Function() peek,
    required Future<void> Function() refresh,
  }) {
    final token = Object();
    _token = token;
    _peek = peek;
    _refresh = refresh;
    return token;
  }

  void detach(Object token) {
    if (!identical(_token, token)) return;
    try {
      _last = _peek?.call();
    } on Object {
      _last = null;
    }
    _token = null;
    _peek = null;
    _refresh = null;
  }

  Future<(MonitorMetricsSample?, bool)> read() async {
    final token = _token;
    final peek = _peek;
    final refresh = _refresh;
    if (token == null || peek == null || refresh == null) return (_last, false);
    try {
      await refresh();
    } on Object {
      return (_last, false);
    }
    if (!identical(_token, token)) return (_last, false);
    try {
      return (peek(), true);
    } on Object {
      return (_last, false);
    }
  }
}

class LiveEngineDiagnosticsSource implements EngineDiagnosticsSource {
  LiveEngineDiagnosticsSource({
    EngineDiagnosticsFeed? feed,
    EngineFlags Function()? flags,
    MonitorEngineDiagnostics? Function()? lastEngine,
    this._recovery,
  }) : _feed = feed ?? EngineDiagnosticsFeed.instance,
       _flags = flags ?? (() => EngineFlags.current),
       _lastEngine =
           lastEngine ?? (() => MonitorController.lastDiagnostics.value);

  final EngineDiagnosticsFeed _feed;
  final EngineFlags Function() _flags;
  final MonitorEngineDiagnostics? Function() _lastEngine;
  final EngineRecovery? _recovery;

  @override
  Future<EngineDiagnosticsSnapshot> read() async {
    final baseFlags = _flags();
    final recovery = _recovery ?? EngineRecovery.instance;
    final adaptiveOverride = recovery.adaptiveOverride.value;
    final flags =
        adaptiveOverride != null &&
            !recovery.appliedAtLaunch &&
            baseFlags.engine == EngineMode.rust
        ? baseFlags.copyWith(adaptive: adaptiveOverride)
        : baseFlags;
    final (sample, live) = await _feed.read();
    final engine = sample?.engine ?? _lastEngine();
    final MetricValue<EngineMode> effective = engine != null
        ? MetricKnown(engine.effectiveMode)
        : flags.engine == EngineMode.legacy
        ? const MetricKnown(EngineMode.legacy)
        : const MetricUnavailable();
    return EngineDiagnosticsSnapshot(
      requestedMode: engine?.requestedMode ?? flags.engine,
      effectiveMode: effective,
      fallbackReason: engine?.fallbackReason,
      flags: flags,
      live: live,
      sample: sample ?? const MonitorMetricsSample(),
    );
  }
}
