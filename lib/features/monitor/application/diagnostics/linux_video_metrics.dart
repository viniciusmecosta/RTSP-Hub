import 'dart:math' as math;

import 'package:flutter/services.dart';

const _unavailable = 'unavailable';

final class LinuxVideoTiming {
  const LinuxVideoTiming({
    required this.count,
    required this.sumUs,
    required this.maxUs,
    required this.p95Us,
    required this.buckets,
  });

  final int count;
  final int sumUs;
  final int maxUs;
  final int p95Us;
  final List<int> buckets;

  static LinuxVideoTiming? parse(Object? raw) {
    if (raw
        case {
          'count': final int count,
          'sum_us': final int sum,
          'max_us': final int maximum,
          'p95_us': final int p95,
          'buckets': final List<Object?> buckets,
        }
        when buckets.every((bucket) => bucket is int)) {
      return LinuxVideoTiming(
        count: count,
        sumUs: sum,
        maxUs: maximum,
        p95Us: p95,
        buckets: List<int>.unmodifiable(buckets.cast<int>()),
      );
    }
    return null;
  }
}

final class LinuxVideoOutput {
  const LinuxVideoOutput({
    required this.outputId,
    required this.textureId,
    required this.renderer,
    required this.threadId,
    required this.counters,
    required this.timings,
  });

  static const counterKeys = [
    'update_callbacks',
    'populates',
    'renders',
    'resizes',
    'size_queries_populate',
    'size_queries_notify',
    'size_queries',
    'context_switch_pairs',
    'updates_frame',
    'updates_empty',
    'renders_new',
    'renders_redraw',
    'renders_repeat',
    'renders_no_frame',
    'frame_info_unavailable',
  ];

  static const timingKeys = [
    'populate',
    'render',
    'make_current',
    'present_interval',
  ];

  final int outputId;
  final int? textureId;
  final String renderer;
  final int? threadId;
  final Map<String, int> counters;
  final Map<String, LinuxVideoTiming> timings;

  static LinuxVideoOutput? parse(Object? row) {
    if (row is! Map || row['output_id'] is! int) return null;
    return LinuxVideoOutput(
      outputId: row['output_id'] as int,
      textureId: switch (row['texture_id']) {
        final int id when id > 0 => id,
        _ => null,
      },
      renderer: switch (row['renderer']) {
        'gl' => 'gl',
        'sw' => 'sw',
        _ => 'unknown',
      },
      threadId: switch (row['thread_id']) {
        final int id when id > 0 => id,
        _ => null,
      },
      counters: {
        for (final key in counterKeys)
          if (row[key] case final int value) key: value,
      },
      timings: {
        for (final key in timingKeys) key: ?LinuxVideoTiming.parse(row[key]),
      },
    );
  }
}

final class LinuxVideoSnapshot {
  const LinuxVideoSnapshot({
    required this.limits,
    required this.batch,
    required this.outputs,
    this.epoch,
  });

  final int? epoch;
  final List<int> limits;
  final LinuxVideoTiming? batch;
  final List<LinuxVideoOutput> outputs;

  static LinuxVideoSnapshot parse(List<Object?> rows) {
    var limits = const <int>[];
    int? epoch;
    LinuxVideoTiming? batch;
    final outputs = <LinuxVideoOutput>[];
    for (final row in rows) {
      if (row is! Map) continue;
      if (row['scope'] == 'manager') {
        if (row['limits_us'] case final List<Object?> raw
            when raw.every((limit) => limit is int)) {
          limits = List<int>.unmodifiable(raw.cast<int>());
        }
        batch = LinuxVideoTiming.parse(row['populate_batch_us']);
        epoch = row['enable_epoch'] is int ? row['enable_epoch'] as int : null;
      } else if (LinuxVideoOutput.parse(row) case final output?) {
        outputs.add(output);
      }
    }
    return LinuxVideoSnapshot(
      limits: limits,
      batch: batch,
      outputs: outputs,
      epoch: epoch,
    );
  }
}

final class LinuxVideoSample {
  const LinuxVideoSample({
    required this.output,
    required this.fields,
    required this.renderNewFps,
  });

  final LinuxVideoOutput output;
  final Map<String, Object> fields;
  final double? renderNewFps;
}

final class LinuxVideoWindowResult {
  const LinuxVideoWindowResult({required this.samples, required this.manager});

  final List<LinuxVideoSample> samples;
  final Map<String, Object>? manager;
}

class LinuxVideoWindow {
  Map<int, LinuxVideoOutput> _previous = const {};
  LinuxVideoTiming? _previousBatch;
  int? _previousAtMs;
  int? _previousEpoch;

  void reset() {
    _previous = const {};
    _previousBatch = null;
    _previousAtMs = null;
    _previousEpoch = null;
  }

  LinuxVideoWindowResult advance(LinuxVideoSnapshot snapshot, int nowMs) {
    if (_previousEpoch != snapshot.epoch) {
      final restarted = _previousEpoch != null;
      if (restarted) reset();
    }
    _previousEpoch = snapshot.epoch;
    final previousAt = _previousAtMs;
    final windowMs = previousAt == null ? null : nowMs - previousAt;
    final usable = windowMs != null && windowMs > 0;
    final samples = [
      for (final output in snapshot.outputs)
        _sample(
          output,
          usable ? _previous[output.outputId] : null,
          usable ? windowMs : null,
          snapshot.limits,
        ),
    ];
    final batch = snapshot.batch;
    Map<String, Object>? manager;
    if (batch != null) {
      manager = {
        ..._timingFields(
          'populate_batch',
          batch,
          usable ? _previousBatch : null,
          snapshot.limits,
        ),
      };
    }
    _previous = {
      for (final output in snapshot.outputs) output.outputId: output,
    };
    _previousBatch = batch;
    _previousAtMs = nowMs;
    return LinuxVideoWindowResult(samples: samples, manager: manager);
  }

  static LinuxVideoSample _sample(
    LinuxVideoOutput output,
    LinuxVideoOutput? previous,
    int? windowMs,
    List<int> limits,
  ) {
    final comparable =
        previous != null &&
        windowMs != null &&
        LinuxVideoOutput.counterKeys.every(
          (key) => (output.counters[key] ?? 0) >= (previous.counters[key] ?? 0),
        );
    final base = comparable ? previous : null;
    int delta(String key) =>
        (output.counters[key] ?? 0) - (base?.counters[key] ?? 0);
    double? renderNewFps;
    var valid = false;
    if (base != null && windowMs != null) {
      final renders = delta('renders');
      final unavailable = delta('frame_info_unavailable');
      final classified =
          delta('renders_new') +
          delta('renders_redraw') +
          delta('renders_repeat') +
          delta('renders_no_frame') +
          unavailable;
      valid =
          output.renderer == 'gl' &&
          (classified - renders).abs() <= 1 &&
          unavailable * 100 <= renders;
      if (valid) renderNewFps = delta('renders_new') * 1000 / windowMs;
    }
    return LinuxVideoSample(
      output: output,
      renderNewFps: renderNewFps,
      fields: {
        'output_id': output.outputId,
        'texture_id': output.textureId ?? _unavailable,
        'renderer': output.renderer,
        'thread_id': output.threadId ?? _unavailable,
        for (final entry in output.counters.entries) entry.key: entry.value,
        for (final entry in output.timings.entries)
          ..._timingFields(
            entry.key,
            entry.value,
            base?.timings[entry.key],
            limits,
          ),
        'window_ms': windowMs ?? _unavailable,
        'render_new_fps': renderNewFps ?? _unavailable,
        'render_new_valid': base != null && valid,
      },
    );
  }

  static Map<String, Object> _timingFields(
    String stage,
    LinuxVideoTiming timing,
    LinuxVideoTiming? previous,
    List<int> limits,
  ) {
    final deltas = _bucketDeltas(timing, previous);
    final windowCount = deltas?.fold<int>(0, (sum, value) => sum + value) ?? 0;
    return {
      '${stage}_count': timing.count,
      '${stage}_sum_us': timing.sumUs,
      if (timing.count > 0) ...{
        '${stage}_max_us': timing.maxUs,
        '${stage}_p95_us': timing.p95Us,
        '${stage}_ms': timing.sumUs / timing.count / 1000,
      } else
        '${stage}_ms': _unavailable,
      '${stage}_win_p95_us': deltas == null || windowCount == 0
          ? _unavailable
          : _windowP95(deltas, windowCount, limits, timing.maxUs),
      '${stage}_bucket_delta': deltas == null
          ? _unavailable
          : {
              for (var i = 0; i < deltas.length; ++i)
                if (deltas[i] > 0)
                  i < limits.length ? '${limits[i]}' : 'inf': deltas[i],
            },
    };
  }

  static List<int>? _bucketDeltas(
    LinuxVideoTiming timing,
    LinuxVideoTiming? previous,
  ) {
    if (previous == null || previous.buckets.length != timing.buckets.length) {
      return null;
    }
    final deltas = <int>[];
    for (var i = 0; i < timing.buckets.length; ++i) {
      final delta = timing.buckets[i] - previous.buckets[i];
      if (delta < 0) return null;
      deltas.add(delta);
    }
    return deltas;
  }

  static int _windowP95(
    List<int> deltas,
    int total,
    List<int> limits,
    int maxUs,
  ) {
    var rank = total - total ~/ 20;
    for (var i = 0; i < deltas.length; ++i) {
      rank -= deltas[i];
      if (rank <= 0) {
        return i < limits.length ? math.min(limits[i], maxUs) : maxUs;
      }
    }
    return maxUs;
  }
}

class LinuxVideoChannel {
  static const _channel = MethodChannel('com.alexmercerind/media_kit_video');
  bool _ready = false;
  bool _polling = false;

  bool get ready => _ready;

  Future<void> setEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<void>(
        'VideoOutputManager.SetDiagnostics',
        enabled,
      );
      _ready = enabled;
    } on MissingPluginException {
      _ready = false;
    } on PlatformException {
      _ready = false;
    }
  }

  Future<void> poll(void Function(LinuxVideoSnapshot snapshot) emit) async {
    if (!_ready || _polling) return;
    _polling = true;
    try {
      final data = await _channel.invokeMethod<Object?>(
        'VideoOutputManager.ReadDiagnostics',
      );
      if (data is! List) return;
      emit(LinuxVideoSnapshot.parse(data));
    } on MissingPluginException {
      _ready = false;
    } on PlatformException {
      return;
    } finally {
      _polling = false;
    }
  }
}
