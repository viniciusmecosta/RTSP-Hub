import 'dart:async';
import 'dart:convert';
import 'dart:io' show ProcessInfo;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../engine/engine_flags.dart';
import 'drop_window.dart';
import 'linux_video_metrics.dart';

abstract final class SessionDiagnosticsFlag {
  static const enabled = bool.fromEnvironment('RTSP_DIAGNOSTICS');
  static const scenario = String.fromEnvironment(
    'RTSP_DIAGNOSTICS_SCENARIO',
    defaultValue: 'unspecified',
  );
}

sealed class MetricValue<T extends Object> {
  const MetricValue();

  Object get encoded;

  MetricValue<R> map<R extends Object>(R? Function(T value) transform) =>
      switch (this) {
        MetricKnown<T>(:final value) => switch (transform(value)) {
          final R mapped => MetricKnown(mapped),
          null => MetricUnavailable<R>(),
        },
        MetricUnknown<T>() => MetricUnknown<R>(),
        MetricUnavailable<T>() => MetricUnavailable<R>(),
      };
}

final class MetricKnown<T extends Object> extends MetricValue<T> {
  const MetricKnown(this.value);

  final T value;

  @override
  Object get encoded => value;

  @override
  bool operator ==(Object other) =>
      other is MetricKnown<T> && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

final class MetricUnknown<T extends Object> extends MetricValue<T> {
  const MetricUnknown();

  @override
  Object get encoded => 'unknown';

  @override
  bool operator ==(Object other) => other is MetricUnknown<T>;

  @override
  int get hashCode => 1;
}

final class MetricUnavailable<T extends Object> extends MetricValue<T> {
  const MetricUnavailable();

  @override
  Object get encoded => 'unavailable';

  @override
  bool operator ==(Object other) => other is MetricUnavailable<T>;

  @override
  int get hashCode => 2;
}

enum SessionPhase { idle, queued, preparing, opening, live }

enum SessionEndReason { pause, failure, dispose }

enum TextureBasis { inferred, requested }

class SessionProbe {
  const SessionProbe({
    required this.generation,
    required this.active,
    required this.reconnects,
    this.inputWidth = const MetricUnknown(),
    this.inputHeight = const MetricUnknown(),
    this.decoder = const MetricUnknown(),
    this.decodeDrops = const MetricUnknown(),
    this.renderDrops = const MetricUnknown(),
    this.textureId = const MetricUnknown(),
    this.nominalFps = const MetricUnknown(),
    this.estimatedVfFps = const MetricUnknown(),
    this.networkIssue,
    this.background,
    this.mpvOptions,
  });

  final int generation;
  final bool active;
  final int reconnects;
  final MetricValue<int> inputWidth;
  final MetricValue<int> inputHeight;
  final MetricValue<String> decoder;
  final MetricValue<int> decodeDrops;
  final MetricValue<int> renderDrops;
  final MetricValue<int> textureId;
  final MetricValue<double> nominalFps;
  final MetricValue<double> estimatedVfFps;
  final bool? networkIssue;
  final bool? background;
  final Map<String, MetricValue<String>>? mpvOptions;
}

typedef MetricsClock = int Function();
typedef MetricsSink = void Function(Map<String, Object> record);
typedef TimingsRegistrar = void Function(TimingsCallback callback);

class FrameTimingWindow {
  FrameTimingWindow({this.capacity = 1200});

  final int capacity;
  final _build = <int>[];
  final _raster = <int>[];

  int get length => _build.length;

  void add({required int buildMicros, required int rasterMicros}) {
    if (_build.length >= capacity) return;
    _build.add(buildMicros);
    _raster.add(rasterMicros);
  }

  Map<String, Object> drain() {
    final summary = <String, Object>{
      'frames': _build.length,
      'ui_p50_ms': _percentile(_build, 0.50),
      'ui_p95_ms': _percentile(_build, 0.95),
      'raster_p50_ms': _percentile(_raster, 0.50),
      'raster_p95_ms': _percentile(_raster, 0.95),
    };
    _build.clear();
    _raster.clear();
    return summary;
  }

  static Object _percentile(List<int> micros, double rank) {
    if (micros.isEmpty) return const MetricUnknown<double>().encoded;
    final sorted = [...micros]..sort();
    final index = ((rank * sorted.length).ceil() - 1).clamp(
      0,
      sorted.length - 1,
    );
    return sorted[index] / 1000;
  }
}

class SessionMetrics {
  SessionMetrics({
    required this.enabled,
    this.scenario = 'unspecified',
    this.minInterval = const Duration(seconds: 1),
    MetricsClock? clock,
    MetricsSink? sink,
    TimingsRegistrar? addTimings,
    this._removeTimings,
    int? Function()? residentBytes,
    this.diagnostics = SessionDiagnosticsFlag.enabled,
    EngineFlags? engineFlags,
    EngineRecovery? engineRecovery,
  }) : epoch = ++_epochs,
       _clock = clock ?? _monotonicClock(),
       _sink = sink ?? _debugSink,
       _residentBytes = residentBytes ?? _currentRss {
    if (!enabled) return;
    (addTimings ?? SchedulerBinding.instance.addTimingsCallback)(_onTimings);
    if (diagnostics && !kIsWeb) {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        _video = _WindowsVideoMetrics();
        unawaited(_video!.setEnabled(true));
      } else if (defaultTargetPlatform == TargetPlatform.linux) {
        _linux = LinuxVideoChannel();
        unawaited(_linux!.setEnabled(true));
      }
      _emitEngineFlags(
        engineFlags ?? EngineFlags.current,
        engineRecovery ?? EngineRecovery.instance,
      );
    }
  }

  factory SessionMetrics.fromEnvironment() => SessionMetrics(
    enabled: SessionDiagnosticsFlag.enabled,
    scenario: SessionDiagnosticsFlag.scenario,
  );

  static const variant = 'legacy';
  static int _epochs = 0;
  static bool _engineFlagsEmitted = false;

  @visibleForTesting
  static void debugResetProcessRecords() => _engineFlagsEmitted = false;

  final bool enabled;
  final bool diagnostics;
  final String scenario;
  final Duration minInterval;
  final int epoch;
  final MetricsClock _clock;
  final MetricsSink _sink;
  final TimingsRegistrar? _removeTimings;
  final int? Function() _residentBytes;
  final _tracks = <_ActiveTrack>[];
  final _frames = FrameTimingWindow();
  _WindowsVideoMetrics? _video;
  LinuxVideoChannel? _linux;
  final _linuxWindow = LinuxVideoWindow();
  final _renderNewByTexture = <int, double?>{};
  Timer? _ticker;
  int _nextSessionId = 0;
  int? _lastProcessAt;
  bool _disposed = false;

  int get preparing =>
      _tracks.where((track) => track.phase == SessionPhase.preparing).length;

  int get opening =>
      _tracks.where((track) => track.phase == SessionPhase.opening).length;

  bool get ticking => _ticker?.isActive ?? false;

  SessionMetricsTrack track() {
    if (!enabled || _disposed) return SessionMetricsTrack.disabled;
    final track = _ActiveTrack(this, ++_nextSessionId);
    _tracks.add(track);
    _syncTicker();
    return track;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _ticker?.cancel();
    _ticker = null;
    _tracks.clear();
    final video = _video;
    if (video != null) unawaited(video.setEnabled(false));
    final linux = _linux;
    if (linux != null) unawaited(linux.setEnabled(false));
    if (!enabled) return;
    (_removeTimings ?? SchedulerBinding.instance.removeTimingsCallback)(
      _onTimings,
    );
  }

  void sampleProcess() => _sampleProcess(scheduled: false);

  void _sampleProcess({required bool scheduled}) {
    if (!enabled || _disposed) return;
    final now = _clock();
    final last = _lastProcessAt;
    if (!scheduled && last != null && now - last < minInterval.inMilliseconds) {
      return;
    }
    _lastProcessAt = now;
    final rss = _residentBytes();
    _emit({
      'kind': 'process',
      't_ms': now,
      'epoch': epoch,
      'variant': variant,
      'scenario': scenario,
      'sessions': _tracks.length,
      'preparing': preparing,
      'opening': opening,
      'cpu_pct': const MetricUnavailable<double>().encoded,
      'gpu_pct': const MetricUnavailable<double>().encoded,
      'rss_mib': rss == null
          ? const MetricUnavailable<double>().encoded
          : rss / (1024 * 1024),
      ..._frames.drain(),
    });
  }

  void _onTimings(List<FrameTiming> timings) {
    if (_disposed) return;
    for (final timing in timings) {
      _frames.add(
        buildMicros: timing.buildDuration.inMicroseconds,
        rasterMicros: timing.rasterDuration.inMicroseconds,
      );
    }
  }

  void _syncTicker() {
    if (_disposed || _tracks.isEmpty) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    if (_ticker != null) return;
    _frames.drain();
    _ticker = Timer.periodic(minInterval, (_) => _tick());
  }

  void _tick() {
    _sampleProcess(scheduled: true);
    final video = _video;
    if (video != null) {
      final ticker = _ticker;
      final now = _clock();
      unawaited(
        video.poll((output) {
          if (ticker != _ticker) return;
          _emit({
            'kind': 'video_output',
            't_ms': now,
            'epoch': epoch,
            'variant': variant,
            'scenario': scenario,
            ...output,
          });
        }),
      );
    }
    final linux = _linux;
    if (linux != null) {
      final ticker = _ticker;
      unawaited(
        linux.poll((snapshot) {
          if (ticker != _ticker) return;
          _emitLinux(snapshot);
        }),
      );
    }
    for (final track in _tracks.toList()) {
      track._runSampler();
    }
  }

  void _emitLinux(LinuxVideoSnapshot snapshot) {
    final now = _clock();
    final result = _linuxWindow.advance(snapshot, now);
    _renderNewByTexture.clear();
    for (final sample in result.samples) {
      final texture = sample.output.textureId;
      if (texture != null) _renderNewByTexture[texture] = sample.renderNewFps;
      final owner = texture == null
          ? null
          : _tracks
                .where((track) => track.associatedTexture == texture)
                .lastOrNull;
      _emit({
        'kind': 'linux_video',
        't_ms': now,
        'epoch': epoch,
        'variant': variant,
        'scenario': scenario,
        'session_id': owner?.sessionId ?? const MetricUnknown<int>().encoded,
        'generation':
            owner?.associatedGeneration ?? const MetricUnknown<int>().encoded,
        'associated': owner != null,
        ...sample.fields,
      });
    }
    final manager = result.manager;
    if (manager != null) {
      _emit({
        'kind': 'linux_video_manager',
        't_ms': now,
        'epoch': epoch,
        'variant': variant,
        'scenario': scenario,
        ...manager,
      });
    }
  }

  void _emitEngineFlags(EngineFlags flags, EngineRecovery recovery) {
    if (_engineFlagsEmitted) return;
    _engineFlagsEmitted = true;
    _emit({
      'kind': 'engine_flags',
      't_ms': _clock(),
      'epoch': epoch,
      'variant': variant,
      'scenario': scenario,
      'engine': flags.engine.name,
      'adaptive': flags.engine == EngineMode.rust && flags.adaptive,
      'adaptive_flag': flags.adaptive,
      'texture': flags.texture.name,
      'open_cap': flags.openCap,
      'defer_thumbnails': flags.deferThumbnails,
      'frame_pacing': !kIsWeb && flags.framePacingOn(defaultTargetPlatform),
      'recovery_applied': recovery.appliedAtLaunch,
      'adaptive_override':
          recovery.adaptiveAtLaunch ?? const MetricUnavailable<bool>().encoded,
    });
  }

  double? _renderNewFps(int? texture) =>
      texture == null ? null : _renderNewByTexture[texture];

  void _remove(_ActiveTrack track) {
    _tracks.remove(track);
    _syncTicker();
  }

  void _emit(Map<String, Object> record) {
    if (_disposed) return;
    _sink(record);
  }

  Map<String, Object> _header(String kind, int now, int sessionId) => {
    'kind': kind,
    't_ms': now,
    'epoch': epoch,
    'session_id': sessionId,
    'variant': variant,
    'scenario': scenario,
  };

  static MetricsClock _monotonicClock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMilliseconds;
  }

  static void _debugSink(Map<String, Object> record) {
    debugPrint('rtsp-metrics ${jsonEncode(record)}');
  }

  static int? _currentRss() {
    if (kIsWeb) return null;
    try {
      return ProcessInfo.currentRss;
    } on Object {
      return null;
    }
  }
}

class SessionMetricsTrack {
  const SessionMetricsTrack._();

  static const disabled = SessionMetricsTrack._();

  bool get enabled => false;

  void bindSampler(Future<void> Function() sampler) {}

  void requested(int generation) {}

  void admitted(int generation) {}

  void opening(int generation) {}

  void playing(int generation) {}

  void frameSignal(int generation) {}

  void ready(int generation, {int? inputWidth, int? inputHeight}) {}

  void textureSized(
    int generation, {
    required int width,
    required int height,
  }) {}

  void ended(SessionEndReason reason) {}

  void sample(SessionProbe probe) {}

  void close() {}
}

class _ActiveTrack extends SessionMetricsTrack {
  _ActiveTrack(this._hub, this.sessionId) : super._();

  final SessionMetrics _hub;
  final int sessionId;
  SessionPhase phase = SessionPhase.idle;
  Future<void> Function()? _sampler;
  bool _sampling = false;
  bool _scheduled = false;
  bool _closed = false;
  int _generation = 0;
  int? _requestAt;
  int? _admitAt;
  int? _lastSampleAt;
  int? _textureWidth;
  int? _textureHeight;
  TextureBasis? _textureBasis;
  int? _dropsGeneration;
  int? _decodeBase;
  int? _renderBase;
  DropWindowState _dropWindow = DropWindowState.initial;
  int? _textureId;
  int? _optionsGeneration;
  bool? _lastBackground;

  int? get associatedTexture =>
      _closed || phase == SessionPhase.idle ? null : _textureId;

  int get associatedGeneration => _generation;

  @override
  bool get enabled => !_closed;

  @override
  void bindSampler(Future<void> Function() sampler) => _sampler = sampler;

  @override
  void requested(int generation) {
    if (_closed) return;
    _generation = generation;
    _requestAt = _hub._clock();
    _admitAt = null;
    _textureWidth = null;
    _textureHeight = null;
    _textureBasis = null;
    _textureId = null;
    _transition(SessionPhase.queued, 'request');
  }

  @override
  void admitted(int generation) {
    if (!_current(generation, SessionPhase.queued)) return;
    _admitAt = _hub._clock();
    _transition(SessionPhase.preparing, 'admit');
  }

  @override
  void opening(int generation) {
    if (!_current(generation, SessionPhase.preparing)) return;
    _transition(SessionPhase.opening, 'open');
  }

  @override
  void playing(int generation) {
    if (_closed || generation != _generation) return;
    _event('playing');
  }

  @override
  void frameSignal(int generation) {
    if (!_current(generation, SessionPhase.opening)) return;
    _event('frame_signal');
  }

  @override
  void ready(int generation, {int? inputWidth, int? inputHeight}) {
    if (!_current(generation, SessionPhase.opening)) return;
    if (inputWidth != null && inputHeight != null) {
      _textureWidth = inputWidth;
      _textureHeight = inputHeight;
      _textureBasis = TextureBasis.inferred;
    }
    _transition(
      SessionPhase.live,
      'ready',
      extra: {
        'input_w': _dimension(inputWidth),
        'input_h': _dimension(inputHeight),
      },
    );
  }

  @override
  void textureSized(int generation, {required int width, required int height}) {
    if (!_current(generation, SessionPhase.live)) return;
    if (_textureBasis == TextureBasis.requested &&
        _textureWidth == width &&
        _textureHeight == height) {
      return;
    }
    _textureWidth = width;
    _textureHeight = height;
    _textureBasis = TextureBasis.requested;
    _event('texture', extra: _texture());
  }

  @override
  void ended(SessionEndReason reason) {
    if (_closed) return;
    _textureId = null;
    if (phase == SessionPhase.idle) return;
    _transition(SessionPhase.idle, 'ended', extra: {'reason': reason.name});
  }

  @override
  void sample(SessionProbe probe) {
    if (_closed) return;
    final now = _hub._clock();
    final last = _lastSampleAt;
    final scheduled = _scheduled;
    _scheduled = false;
    if (!scheduled &&
        last != null &&
        now - last < _hub.minInterval.inMilliseconds) {
      return;
    }
    _lastSampleAt = now;
    if (_dropsGeneration != probe.generation) {
      _dropsGeneration = probe.generation;
      _decodeBase = null;
      _renderBase = null;
      _dropWindow = DropWindowState.initial;
    }
    final decode = _delta(probe.decodeDrops, _decodeBase);
    _decodeBase = decode.base;
    final render = _delta(probe.renderDrops, _renderBase);
    _renderBase = render.base;
    final requestAt = _requestAt;
    final admitAt = _admitAt;
    final current = probe.generation == _generation;
    final nominalFps = switch (probe.nominalFps) {
      MetricKnown<double>(:final value) => value,
      _ => null,
    };
    final background = probe.background;
    if (background != null) {
      if (_lastBackground != null && _lastBackground != background) {
        _dropWindow = DropWindowState.initial;
      }
      _lastBackground = background;
    }
    final window = advanceDropWindow(
      _dropWindow,
      nowMs: now,
      decodeDrops: probe.decodeDrops,
      renderDrops: probe.renderDrops,
      nominalFps: nominalFps,
    );
    _dropWindow = window.next;
    final live = current && phase != SessionPhase.idle;
    if (live) {
      _textureId = switch (probe.textureId) {
        MetricKnown<int>(:final value) => value,
        _ => _textureId,
      };
    }
    final dropSample = window.sample;
    _hub._emit({
      ..._hub._header('session', now, sessionId),
      'generation': probe.generation,
      'active': probe.active,
      'input_w': probe.inputWidth.encoded,
      'input_h': probe.inputHeight.encoded,
      ...current
          ? _texture()
          : {
              'texture_w': const MetricUnknown<int>().encoded,
              'texture_h': const MetricUnknown<int>().encoded,
              'texture_basis': const MetricUnknown<String>().encoded,
            },
      'decoder': probe.decoder.encoded,
      'renderer': const MetricUnavailable<String>().encoded,
      'queue_ms': current && requestAt != null && admitAt != null
          ? admitAt - requestAt
          : const MetricUnknown<int>().encoded,
      'drops_decode': decode.value.encoded,
      'drops_render': render.value.encoded,
      'fps_presented': const MetricUnavailable<double>().encoded,
      'reconnects': probe.reconnects,
      'texture_id': probe.textureId.encoded,
      'nominal_fps': probe.nominalFps.encoded,
      'frame_interval_us':
          nominalFps == null || !nominalFps.isFinite || nominalFps <= 0
          ? const MetricUnavailable<int>().encoded
          : (1000000 / nominalFps).round(),
      'dropped_frames':
          dropSample?.droppedFrames ?? const MetricUnavailable<int>().encoded,
      'total_frames':
          dropSample?.totalFrames ?? const MetricUnavailable<int>().encoded,
      'network_issue':
          probe.networkIssue ?? const MetricUnavailable<bool>().encoded,
      'background': probe.background ?? const MetricUnavailable<bool>().encoded,
      'c4_state': probe.background == true
          ? 'background'
          : probe.networkIssue == true
          ? 'network_issue'
          : window.discard?.name ?? 'ok',
      'estimated_vf_fps': probe.estimatedVfFps.encoded,
      'render_new_fps':
          (live ? _hub._renderNewFps(_textureId) : null) ??
          const MetricUnavailable<double>().encoded,
    });
    final options = probe.mpvOptions;
    if (options != null && current && _optionsGeneration != probe.generation) {
      _optionsGeneration = probe.generation;
      _hub._emit({
        ..._hub._header('mpv_options', now, sessionId),
        'generation': probe.generation,
        'texture_id': probe.textureId.encoded,
        for (final entry in options.entries) entry.key: entry.value.encoded,
      });
    }
  }

  @override
  void close() {
    if (_closed) return;
    ended(SessionEndReason.dispose);
    _closed = true;
    _sampler = null;
    _hub._remove(this);
  }

  void _runSampler() {
    final sampler = _sampler;
    if (_closed || _sampling || sampler == null) return;
    _sampling = true;
    _scheduled = true;
    unawaited(
      sampler().catchError((Object _) {}).whenComplete(() {
        _sampling = false;
        _scheduled = false;
      }),
    );
  }

  bool _current(int generation, SessionPhase expected) =>
      !_closed && generation == _generation && phase == expected;

  void _transition(
    SessionPhase next,
    String name, {
    Map<String, Object> extra = const {},
  }) {
    phase = next;
    _event(name, extra: extra);
  }

  void _event(String name, {Map<String, Object> extra = const {}}) {
    final now = _hub._clock();
    final requestAt = _requestAt;
    _hub._emit({
      ..._hub._header('phase', now, sessionId),
      'generation': _generation,
      'phase': name,
      'since_request_ms': requestAt == null
          ? const MetricUnknown<int>().encoded
          : now - requestAt,
      'preparing': _hub.preparing,
      'opening': _hub.opening,
      ...extra,
    });
  }

  Map<String, Object> _texture() => {
    'texture_w': _dimension(_textureWidth),
    'texture_h': _dimension(_textureHeight),
    'texture_basis':
        _textureBasis?.name ?? const MetricUnknown<String>().encoded,
  };

  static Object _dimension(int? value) =>
      value == null || value <= 0 ? const MetricUnknown<int>().encoded : value;

  static ({MetricValue<int> value, int? base}) _delta(
    MetricValue<int> counter,
    int? base,
  ) => switch (counter) {
    MetricKnown<int>(:final value) => (
      value: base == null || value < base
          ? const MetricUnknown<int>()
          : MetricKnown(value - base),
      base: value,
    ),
    _ => (value: counter, base: null),
  };
}

class _WindowsVideoMetrics {
  static const _channel = MethodChannel('com.alexmercerind/media_kit_video');
  bool _ready = false;
  bool _polling = false;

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

  Future<void> poll(MetricsSink emit) async {
    if (!_ready || _polling) return;
    _polling = true;
    try {
      final data = await _channel.invokeMethod<Object?>(
        'VideoOutputManager.ReadDiagnostics',
      );
      if (data is! List) return;
      for (final row in data) {
        if (row is! Map || row['output_id'] is! int) continue;
        emit({
          'output_id': row['output_id'] as int,
          'renderer': switch (row['renderer']) {
            'hardware' => 'hardware',
            'software' => 'software',
            _ => 'unknown',
          },
          for (final key in const [
            'angle_fallback',
            'angle_partial',
            'destroying',
            'destroy_without_texture',
            'closed',
          ])
            if (row[key] case final bool value) key: value,
          for (final key in const [
            'skipped_render',
            'skipped_release',
            'enqueued',
            'queue_depth_max',
          ])
            if (row[key] case final int value) key: value,
          for (final stage in const [
            'queue',
            'resize',
            'render',
            'gl_finish',
            'draw_wait',
            'read_wait',
            'copy',
            'flush',
          ])
            ..._timing(stage, row[stage]),
        });
      }
    } on MissingPluginException {
      _ready = false;
    } on PlatformException {
      return;
    } finally {
      _polling = false;
    }
  }

  static Map<String, Object> _timing(String stage, Object? timing) {
    if (timing case {
      'count': final int count,
      'sum_us': final int sum,
      'max_us': final int maximum,
      'p95_us': final int p95,
    }) {
      return {
        '${stage}_count': count,
        '${stage}_sum_us': sum,
        if (count > 0) ...{
          '${stage}_max_us': maximum,
          '${stage}_p95_us': p95,
          '${stage}_ms': sum / count / 1000,
        } else
          '${stage}_ms': const MetricUnknown<double>().encoded,
      };
    }
    return const {};
  }
}
