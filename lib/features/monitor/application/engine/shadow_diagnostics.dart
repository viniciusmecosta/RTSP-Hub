import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../diagnostics/session_metrics.dart';
import 'bridge/engine_abi.dart';
import 'shadow_trace.dart';

final class ShadowDiagnostics {
  ShadowDiagnostics({this.capacity = 256, this._sink});

  factory ShadowDiagnostics.fromEnvironment() => ShadowDiagnostics(
    sink: SessionDiagnosticsFlag.enabled ? _debugSink : null,
  );

  static final ShadowDiagnostics process = ShadowDiagnostics.fromEnvironment();

  final int capacity;
  final MetricsSink? _sink;
  final _recent = ListQueue<ShadowDivergence>();
  final _counts = <ShadowDivergenceKind, int>{};
  final _actions = <ShadowAction, int>{};
  int _compared = 0;
  int _ignoredFacts = 0;
  EngineFallbackReason? _fallback;

  List<ShadowDivergence> get recent => List.unmodifiable(_recent);
  Map<ShadowDivergenceKind, int> get counts => Map.unmodifiable(_counts);
  Map<ShadowAction, int> get actions => Map.unmodifiable(_actions);
  int get compared => _compared;
  int get ignoredFacts => _ignoredFacts;
  EngineFallbackReason? get fallback => _fallback;
  int get unexpected => _counts[ShadowDivergenceKind.unexpected] ?? 0;
  int get registered => _counts.entries
      .where((entry) => entry.key.registered)
      .fold(0, (sum, entry) => sum + entry.value);
  int get total => _counts.values.fold(0, (sum, value) => sum + value);

  void attemptCompared() => _compared++;

  void factIgnored() => _ignoredFacts++;

  void record(ShadowDivergence divergence) {
    _counts.update(divergence.kind, (value) => value + 1, ifAbsent: () => 1);
    _actions.update(divergence.action, (value) => value + 1, ifAbsent: () => 1);
    _recent.addLast(divergence);
    while (_recent.length > capacity) {
      _recent.removeFirst();
    }
    final sink = _sink;
    if (sink == null) return;
    sink({
      for (final entry in divergence.toJson().entries)
        if (entry.value != null) entry.key: entry.value!,
    });
  }

  void unavailable(EngineFallbackReason reason) {
    _fallback ??= reason;
    _sink?.call({'kind': 'shadow_unavailable', 'reason': reason.name});
  }

  Map<String, Object> summary() => {
    'compared': _compared,
    'ignored_facts': _ignoredFacts,
    'total': total,
    'unexpected': unexpected,
    'registered': registered,
    for (final entry in _counts.entries) 'class_${entry.key.name}': entry.value,
    'fallback': ?_fallback?.name,
  };

  static void _debugSink(Map<String, Object> record) {
    debugPrint('rtsp-shadow ${jsonEncode(record)}');
  }
}
