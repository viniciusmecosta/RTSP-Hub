import 'dart:async';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../../camera_catalog/domain/camera_device.dart';
import '../../domain/rtsp_render_size.dart';
import '../diagnostics/session_metrics.dart';
import 'monitor_engine.dart';
import 'playback_adapter.dart';
import 'shadow_monitor.dart';
import 'shadow_trace.dart';

typedef PlaybackTap = PlaybackAdapter Function(PlaybackAdapter playback);
typedef LegacyEngineBuilder = LegacyMonitorEngine Function(
  PlaybackTap tap,
  VoidCallback notify,
);

MonitorEngine createMonitorEngine({
  required LegacyEngineBuilder legacy,
  required VoidCallback notifyListeners,
  ShadowMonitors? shadows,
  ShadowSessionSpec? shadow,
}) {
  if (shadows == null || shadow == null) {
    return legacy(_untapped, notifyListeners);
  }
  return ShadowMonitorEngine(shadows.link(shadow), legacy, notifyListeners);
}

PlaybackAdapter _untapped(PlaybackAdapter playback) => playback;

final class ShadowMonitorEngine implements MonitorEngine {
  ShadowMonitorEngine(
    this._link,
    LegacyEngineBuilder build,
    VoidCallback notifyListeners,
  ) {
    _legacy = build((inner) => ShadowPlaybackTap._(inner, this), () {
      _flushClose();
      notifyListeners();
    });
    _legacy.firstFrameRendered.addListener(_onFirstFrame);
  }

  final ShadowLink _link;
  late final LegacyMonitorEngine _legacy;
  final _pendingCloses = <ShadowPlaybackTap>[];
  bool _paused = false;
  bool _released = false;

  ShadowLink get link => _link;

  @override
  ValueNotifier<CameraPlaybackStatus> get status => _legacy.status;
  @override
  ValueNotifier<String?> get error => _legacy.error;
  @override
  ValueNotifier<bool> get firstFrameRendered => _legacy.firstFrameRendered;
  @override
  PlaybackAdapter? get playback => _legacy.playback;
  @override
  int get generation => _legacy.generation;
  @override
  int get reconnectAttempts => _legacy.reconnectAttempts;
  @override
  int? get firstFrameLatencyMs => _legacy.firstFrameLatencyMs;
  @override
  Duration? get nextRetryDelay => _legacy.nextRetryDelay;
  @override
  String? get hardwareDecoder => _legacy.hardwareDecoder;
  @override
  int? get droppedFrames => _legacy.droppedFrames;
  @override
  bool get isBackground => _legacy.isBackground;
  @override
  bool get authenticationFailed => _legacy.authenticationFailed;
  @override
  set authenticationFailed(bool value) => _legacy.authenticationFailed = value;
  @override
  CameraDevice? get currentCamera => _legacy.currentCamera;
  @override
  bool? get currentMainStream => _legacy.currentMainStream;

  @override
  void attachMetrics(SessionMetricsTrack metrics) =>
      _legacy.attachMetrics(metrics);

  @override
  Future<void> refreshDiagnostics() => _legacy.refreshDiagnostics();

  @override
  Future<void> setBackground(bool background) {
    if (!_released) _link.background(background);
    return _legacy.setBackground(background);
  }

  @override
  void updateConnectionPriority(int priority) =>
      _legacy.updateConnectionPriority(priority);

  @override
  void updateRenderBox(Size physicalSize) {
    if (!_released &&
        _link.sizedTextures &&
        physicalSize.isFinite &&
        !physicalSize.isEmpty) {
      _link.resize(physicalSize.width.round(), physicalSize.height.round());
    }
    _legacy.updateRenderBox(physicalSize);
  }

  @override
  Future<void> start() {
    if (!_released) {
      final retryable =
          status.value == CameraPlaybackStatus.error ||
          (status.value == CameraPlaybackStatus.reconnecting &&
              playback == null);
      if (!_paused && retryable) {
        _link.explicitRetry();
      } else {
        _link.desire(true);
      }
    }
    _paused = false;
    return _legacy.start();
  }

  @override
  Future<void> pause() {
    if (!_released) {
      _paused = true;
      _link.pause();
    }
    return _legacy.pause();
  }

  @override
  Future<void> disposeSession() {
    if (!_released) {
      _released = true;
      _legacy.firstFrameRendered.removeListener(_onFirstFrame);
      _link.release();
    }
    return _legacy.disposeSession();
  }

  void _onFirstFrame() {
    if (!_legacy.firstFrameRendered.value) return;
    final tap = _legacy.playback;
    if (tap is! ShadowPlaybackTap) return;
    final width = tap.width ?? 0;
    final height = tap.height ?? 0;
    final rect = tap.videoController?.rect.value;
    _link.ready(
      tap.attempt,
      width,
      height,
      rect == null ? width : rect.width.floor(),
      rect == null ? height : rect.height.floor(),
    );
  }

  void _closed(ShadowPlaybackTap tap) {
    tap._link.freeze(tap.attempt);
    _pendingCloses.add(tap);
    scheduleMicrotask(_flushClose);
  }

  void _flushClose() {
    if (_pendingCloses.isEmpty) return;
    final pending = List.of(_pendingCloses);
    _pendingCloses.clear();
    for (final tap in pending) {
      _decideClose(tap);
    }
  }

  void _decideClose(ShadowPlaybackTap tap) {
    final message = _legacy.error.value;
    final cause = ShadowTrace.causeOfLegacy(message);
    ShadowDecision decision(ShadowAction action, [int? deadline]) =>
        ShadowDecision(
          session: _link.session,
          attempt: tap.attempt,
          action: action,
          cause: cause,
          deadlineMs: deadline,
        );
    final retry = _legacy.nextRetryDelay;
    _link.decided(tap.attempt, [
      decision(ShadowAction.close),
      if (cause != ShadowCause.intent)
        if (_legacy.status.value == CameraPlaybackStatus.error)
          decision(ShadowAction.fail)
        else if (retry != null)
          decision(
            ShadowAction.retry,
            ShadowTrace.retryBand(retry.inMilliseconds),
          ),
    ]);
  }
}

final class ShadowPlaybackTap implements PlaybackAdapter, ShadowSampleSource {
  ShadowPlaybackTap._(this._inner, this._engine) : _link = _engine._link {
    attempt = _link.beginAttempt(this);
  }

  final PlaybackAdapter _inner;
  final ShadowMonitorEngine _engine;
  final ShadowLink _link;
  late final int attempt;
  Future<void>? _closing;

  bool get _stale => _closing != null;

  void _report(Object failure) {
    if (_stale) return;
    _link.failure(attempt, ShadowTrace.failureKind(failure));
  }

  Future<T> _observe<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on Object catch (failure) {
      _report(failure);
      rethrow;
    }
  }

  @override
  Player get player => _inner.player;
  @override
  VideoController? get videoController => _inner.videoController;
  @override
  Stream<PlayerLog> get logs => _inner.logs;
  @override
  Stream<String> get errors => _inner.errors.map((message) {
    if (!_stale &&
        !(_engine._legacy.firstFrameRendered.value && _inner.playing)) {
      _report(message);
    }
    return message;
  });
  @override
  Stream<Duration> get positions => _inner.positions.map((position) {
    if (!_stale) _link.position(attempt, position);
    return position;
  });
  @override
  Stream<bool> get playingEvents => _inner.playingEvents;
  @override
  Stream<void> get videoSizeChanges => _inner.videoSizeChanges;
  @override
  bool get playing => _inner.playing;
  @override
  bool get buffering => _inner.buffering;
  @override
  bool get completed => _inner.completed;
  @override
  int? get width => _inner.width;
  @override
  int? get height => _inner.height;
  @override
  String? get currentResolution => _inner.currentResolution;
  @override
  double? get currentFramesPerSecond => _inner.currentFramesPerSecond;
  @override
  int? get currentBitrate => _inner.currentBitrate;
  @override
  bool get supportsDiagnostics => _inner.supportsDiagnostics;

  @override
  Future<void> prepare({required bool liveTuning}) =>
      _observe(() => _inner.prepare(liveTuning: liveTuning));

  @override
  void attachSurface() => _inner.attachSurface();

  @override
  Future<void> open() => _observe(() async {
    await _inner.open();
    if (!_stale) _link.opened(attempt);
  });

  @override
  Future<void> disableAudio() => _observe(_inner.disableAudio);

  @override
  Future<void> waitForFirstFrame({
    required bool Function() isCurrent,
    required VoidCallback onSignal,
  }) => _observe(
    () => _inner.waitForFirstFrame(isCurrent: isCurrent, onSignal: onSignal),
  );

  @override
  Future<void> setDecodeBudget(bool background) async {
    if (!_stale) _link.budget(attempt, background);
    await _inner.setDecodeBudget(background);
    if (!_stale) _link.budgetApplied(attempt, background);
  }

  @override
  Future<bool> applyDecodeBudget(String skipFrame) =>
      _inner.applyDecodeBudget(skipFrame);

  @override
  void releaseDecodeBudget() => _inner.releaseDecodeBudget();

  @override
  Future<void> setTextureSize(RtspRenderSize? size) {
    if (!_stale) _link.texture(attempt, size);
    return _inner.setTextureSize(size);
  }

  @override
  Future<HealthSample> probeHealth() async {
    final sample = await _inner.probeHealth();
    if (!_stale) {
      _link.probe(
        attempt,
        videoPts: sample.videoPts,
        inputBytesPerSecond: sample.inputBytesPerSecond,
      );
    }
    return sample;
  }

  @override
  Future<double?> probeLatency() async {
    final buffered = await _inner.probeLatency();
    if (!_stale) _link.latency(attempt, buffered);
    return buffered;
  }

  @override
  Future<String?> readHardwareDecoder() => _inner.readHardwareDecoder();

  @override
  Future<int?> readDroppedFrames() => _inner.readDroppedFrames();

  @override
  Future<PlaybackMetrics> probeMetrics() => _inner.probeMetrics();

  @override
  Future<Uint8List?> screenshot() => _inner.screenshot();

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() {
    _engine._closed(this);
    return _inner.close().whenComplete(() => _link.closed(attempt));
  }
}
