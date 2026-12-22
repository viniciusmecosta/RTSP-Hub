import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../../../camera_catalog/domain/camera_device.dart';
import '../../domain/rtsp_buffer_policy.dart';
import '../../domain/rtsp_render_size.dart';
import '../../domain/rtsp_stream_uri.dart';
import '../../domain/stream_selection_policy.dart';
import '../diagnostics/drop_window.dart';
import '../diagnostics/session_metrics.dart';
import '../rtsp_connection_coordinator.dart';
import '../rtsp_session.dart';
import 'bridge/engine_abi.dart';
import 'bridge/engine_bridge.dart';
import 'bridge/engine_bridge_factory.dart';
import 'bridge/engine_envelope.dart';
import 'bridge/engine_event_queue.dart';
import 'engine_diagnostics.dart';
import 'engine_flags.dart';
import 'legacy_player_factory.dart';
import 'monitor_engine.dart';
import 'playback_adapter.dart';
import 'shadow_monitor.dart';

sealed class ResolvedCameraOpen {
  const ResolvedCameraOpen();
}

final class ResolvedCameraReady extends ResolvedCameraOpen {
  const ResolvedCameraReady({
    required this.camera,
    required this.password,
    required this.defaultPort,
  });

  final CameraDevice camera;
  final String? password;
  final int defaultPort;
}

final class ResolvedCameraFailed extends ResolvedCameraOpen {
  const ResolvedCameraFailed(this.outcome);

  final EngineEffectOutcome outcome;
}

typedef MonitorOpenResolver = Future<ResolvedCameraOpen> Function(
  String cameraId,
);

typedef EngineBridgeBuilder = EngineBridge Function({
  required EngineClock clock,
  required EngineFallbackLatch latch,
});

typedef PlaybackAdapterBuilder = PlaybackAdapter Function({
  required Uri Function() resolveStream,
  required int bufferSize,
  required Duration? timeout,
});

typedef LegacySessionBuilder = RtspSession Function({
  required CameraDevice camera,
  required String? password,
  required int defaultPort,
  required int bufferMs,
  required bool useMainStream,
  required RtspConnectionCoordinator connectionCoordinator,
  required int connectionPriority,
  ShadowMonitors? shadowMonitors,
  ShadowLayoutSpec? shadowLayout,
});

@immutable
final class MonitorSlotIntent {
  const MonitorSlotIntent({
    required this.camera,
    required this.rawCamera,
    required this.visible,
    required this.hasSubStream,
    this.revisionOverride,
  });

  final CameraDevice camera;
  final CameraDevice rawCamera;
  final bool visible;
  final bool hasSubStream;
  final int? revisionOverride;
}

@immutable
final class MonitorLayoutIntent {
  const MonitorLayoutIntent({
    required this.slots,
    required this.focusedCameraId,
    required this.simpleMode,
    required this.resourceMode,
    required this.defaultStreamMode,
    required this.manualMainStream,
    required this.bufferMs,
    required this.defaultPort,
    required this.television,
    required this.desktop,
    required this.liveTuning,
    required this.active,
    required this.resolveOpen,
  });

  final List<MonitorSlotIntent> slots;
  final String? focusedCameraId;
  final bool simpleMode;
  final String resourceMode;
  final String defaultStreamMode;
  final bool? manualMainStream;
  final int bufferMs;
  final int defaultPort;
  final bool television;
  final bool desktop;
  final bool liveTuning;
  final bool active;
  final MonitorOpenResolver resolveOpen;

  EngineAdmissionProfile get admissionProfile => television
      ? EngineAdmissionProfile.television
      : resourceMode == 'light'
      ? EngineAdmissionProfile.light
      : EngineAdmissionProfile.standard;

  ShadowLayoutSpec toShadowLayoutSpec() => ShadowLayoutSpec(
    profile: admissionProfile,
    resourceMode: ShadowLayoutSpec.parseResourceMode(resourceMode),
    defaultStreamMode: ShadowLayoutSpec.parseDefaultStreamMode(
      defaultStreamMode,
    ),
    simpleMode: simpleMode,
    desktop: desktop,
    manualStream: manualMainStream == null
        ? null
        : (manualMainStream! ? EngineStreamKind.main : EngineStreamKind.sub),
    focusedKey: focusedCameraId,
  );

  bool useMainStreamFor(String cameraId, {required bool hasSubStream}) =>
      StreamSelectionPolicy.useMainStream(
        resourceMode: resourceMode,
        defaultStreamMode: simpleMode ? 'sub' : defaultStreamMode,
        focused: simpleMode && focusedCameraId == cameraId,
        manualChoice: simpleMode ? null : manualMainStream,
        hasSubStream: hasSubStream,
        upgradeFocusedStream: StreamSelectionPolicy.upgradesFocusedStream(
          resourceMode: resourceMode,
          desktop: desktop,
        ),
      );

  MonitorLayoutIntent copyWith({
    bool? active,
    String? focusedCameraId,
    bool clearFocus = false,
  }) => MonitorLayoutIntent(
    slots: slots,
    focusedCameraId: clearFocus
        ? null
        : (focusedCameraId ?? this.focusedCameraId),
    simpleMode: simpleMode,
    resourceMode: resourceMode,
    defaultStreamMode: defaultStreamMode,
    manualMainStream: manualMainStream,
    bufferMs: bufferMs,
    defaultPort: defaultPort,
    television: television,
    desktop: desktop,
    liveTuning: liveTuning,
    active: active ?? this.active,
    resolveOpen: resolveOpen,
  );
}

final class MonitorController {
  MonitorController({
    EngineFlags? flags,
    this._bridgeFactory,
    EngineClock? clock,
    EngineFallbackLatch? fallbackLatch,
    this._playerFactory = const LegacyPlayerFactory(),
    this._playbackBuilder,
    this._legacySessionBuilder,
    ShadowMonitors? shadowMonitors,
    this._metricsTrackFactory,
    this._onSessionsChanged,
    this._onDiagnosticsChanged,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.closeTimeout = const Duration(seconds: 10),
    this.retryEnabled = true,
    int? jitterSeed,
    bool? sizedTextures,
    this._legacyConnectionSpacing,
  }) : _flags = flags ?? EngineFlags.current,
       _clock = clock ?? monotonicEngineClock(),
       _fallbackLatch = fallbackLatch ?? EngineFallbackLatch.process,
       _jitterSeed = jitterSeed ?? Random().nextInt(1 << 31),
       _sizedTextures =
           sizedTextures ?? (flags ?? EngineFlags.current).sizesTextures {
    final requested = _flags.engine;
    switch (requested) {
      case EngineMode.legacy:
        _effectiveMode = EngineMode.legacy;
      case EngineMode.shadow:
        _effectiveMode = EngineMode.shadow;
        _shadowMonitors = _resolveShadowMonitors(shadowMonitors);
      case EngineMode.rust:
        final latched = _fallbackLatch.reason;
        if (latched != null) {
          _effectiveMode = EngineMode.legacy;
          _fallbackReason = latched;
          _fallenBack = true;
        } else if (_bridgeFactory == null) {
          final preflight = engineBridgePreflightReason();
          if (preflight != null) {
            _fallbackLatch.trip(preflight);
            _effectiveMode = EngineMode.legacy;
            _fallbackReason = preflight;
            _fallenBack = true;
          } else {
            _effectiveMode = EngineMode.rust;
          }
        } else {
          _effectiveMode = EngineMode.rust;
        }
    }
    _adaptiveEnabled = _flags.adaptive;
    final initial = MonitorEngineDiagnostics(
      requestedMode: requested,
      effectiveMode: _effectiveMode,
      fallbackReason: _fallbackReason,
      epoch: _epoch,
      adaptiveEnabled: _effectiveMode == EngineMode.rust && _adaptiveEnabled,
    );
    _diagnostics = ValueNotifier(initial);
    lastDiagnostics.value = initial;
    _onDiagnosticsChanged?.call(initial);
  }

  static int _epochCounter = 0;
  static final ValueNotifier<MonitorEngineDiagnostics?> lastDiagnostics =
      ValueNotifier(null);

  final EngineFlags _flags;
  final EngineBridgeBuilder? _bridgeFactory;
  final EngineClock _clock;
  final EngineFallbackLatch _fallbackLatch;
  final LegacyPlayerFactory _playerFactory;
  final PlaybackAdapterBuilder? _playbackBuilder;
  final LegacySessionBuilder? _legacySessionBuilder;
  final SessionMetricsTrack Function()? _metricsTrackFactory;
  final VoidCallback? _onSessionsChanged;
  final ValueChanged<MonitorEngineDiagnostics>? _onDiagnosticsChanged;
  final Duration firstFrameTimeout;
  final Duration closeTimeout;
  final bool retryEnabled;
  final int _jitterSeed;
  final bool _sizedTextures;
  final Duration? _legacyConnectionSpacing;

  late final ValueNotifier<MonitorEngineDiagnostics> _diagnostics;
  late EngineMode _effectiveMode;
  EngineFallbackReason? _fallbackReason;
  EngineStatus? _fallbackStatus;
  bool _recovery = false;
  bool _adaptiveEnabled = false;
  EngineAdaptiveState _adaptiveState = EngineAdaptiveState.disabled;
  int _epoch = 0;
  bool _fallenBack = false;
  bool _disposed = false;
  bool _appActive = true;
  bool _ownsShadowMonitors = false;
  ShadowMonitors? _shadowMonitors;

  final _connections = RtspConnectionCoordinator();
  final _sessions = <String, RtspSession>{};
  final _rustEngines = <String, _RustSessionEngine>{};
  final _legacyMeta = <String, _LegacySessionMeta>{};
  final _cameraDrains = <String, Future<void>>{};
  final _migratingCameras = <String, Future<void>>{};
  final Map<String, Future<void>> _teardowns = {};
  Future<void>? _disposing;
  int _legacySyncGen = 0;
  MonitorLayoutIntent? _latestIntent;

  EngineBridge? _bridge;
  StreamSubscription<EngineStepOutput>? _outputsSub;
  StreamSubscription<EngineBridgeFailure>? _failuresSub;
  final _sourcesByCamera = <String, _SourceRecord>{};
  final _sourcesById = <EngineId, _SourceRecord>{};
  final _attempts = <(EngineId, EngineId), _RustAttempt>{};
  final _closingAttempts = <(EngineId, EngineId), _RustAttempt>{};
  final _latestGenerationBySession = <EngineId, EngineId>{};
  final _seenOps = _BoundedOpSet();
  final _boxBySlot = <int, (int, int)>{};
  final _slotCameraIds = <String>[];
  final _slotVisible = <bool>[];
  final _boxByCamera = <String, (int, int)>{};
  final _slotsByCamera = <String, List<int>>{};
  int _nextSourceId = 1;
  int _pageRevision = 0;
  int _pendingOpens = 0;

  ValueListenable<MonitorEngineDiagnostics> get diagnostics => _diagnostics;
  EngineMode get requestedMode => _flags.engine;
  EngineMode get effectiveMode => _effectiveMode;
  EngineFallbackReason? get fallbackReason => _fallbackReason;
  bool get isRustActive => _effectiveMode == EngineMode.rust && !_fallenBack;
  bool get adaptiveEnabled => isRustActive && _adaptiveEnabled;
  EngineAdaptiveStep get adaptiveStep =>
      adaptiveEnabled ? _adaptiveState.step : EngineAdaptiveStep.none;
  EngineAdaptiveReason get adaptiveReason =>
      adaptiveEnabled ? _adaptiveState.reason : EngineAdaptiveReason.none;
  int? get suggestedPageSize =>
      adaptiveEnabled ? _adaptiveState.suggestedPageSize : null;
  bool get defersThumbnails =>
      adaptiveStep.index >= EngineAdaptiveStep.deferAndSpace.index;
  int get openingConnections =>
      isRustActive ? _pendingOpens : _connections.openingConnections;
  int get queuedOpens {
    if (!isRustActive) return _connections.queuedOpens;
    var count = 0;
    for (final record in _sourcesById.values) {
      final view = record.lastView;
      if (view == null || view.ready || view.retryAtMs != null) continue;
      if (view.status != EngineSessionStatus.connecting &&
          view.status != EngineSessionStatus.reconnecting) {
        continue;
      }
      final key = (view.session, view.generation);
      final attempt = _attempts[key];
      final opening = attempt != null && !attempt.closed && !attempt.closeSent;
      final closing = _closingAttempts.containsKey(key);
      if (!opening && !closing) count++;
    }
    return count;
  }

  Map<String, RtspSession> get sessions => Map.unmodifiable(_sessions);
  RtspSession? sessionFor(String cameraId) => _sessions[cameraId];
  ShadowMonitor? get shadowMonitor => _shadowMonitors?.monitorOf(_connections);
  RtspConnectionCoordinator get connectionCoordinator => _connections;

  ShadowMonitors _resolveShadowMonitors(ShadowMonitors? injected) {
    if (injected != null) return injected;
    if (_bridgeFactory != null) {
      _ownsShadowMonitors = true;
      return ShadowMonitors(
        bridgeFactory: (clock) =>
            _bridgeFactory(clock: clock, latch: _fallbackLatch),
        clock: _clock,
        jitterSeed: _jitterSeed,
        sizedTextures: _sizedTextures,
        observeLifecycle: false,
      );
    }
    if (ShadowMonitors.platform case final platform?) return platform;
    _ownsShadowMonitors = true;
    return ShadowMonitors(
      bridgeFactory: (clock) =>
          createEngineBridge(latch: _fallbackLatch, clock: clock),
      clock: _clock,
      jitterSeed: _jitterSeed,
      sizedTextures: _sizedTextures,
      observeLifecycle: false,
    );
  }

  Future<void> syncLayout(MonitorLayoutIntent intent) {
    if (_disposed) return Future.value();
    _latestIntent = intent;
    if (_effectiveMode == EngineMode.rust && !_fallenBack) {
      _syncRust(intent);
      return Future.value();
    }
    return _syncLegacy(intent);
  }

  void updateFocus(String? focusedCameraId) {
    if (_disposed) return;
    final intent = _latestIntent;
    if (intent == null) return;
    final updated = intent.copyWith(
      focusedCameraId: focusedCameraId,
      clearFocus: focusedCameraId == null,
    );
    _latestIntent = updated;
    if (_effectiveMode == EngineMode.rust && !_fallenBack) {
      _syncRust(updated);
      return;
    }
    if (_effectiveMode == EngineMode.shadow) {
      _shadowMonitors?.configureLayout(
        _connections,
        updated.toShadowLayoutSpec(),
      );
    }
    for (final entry in _sessions.entries) {
      unawaited(
        entry.value.setBackground(
          focusedCameraId != null && entry.key != focusedCameraId,
        ),
      );
    }
  }

  void setLifecycleActive(bool active) {
    if (_disposed || _appActive == active) return;
    _appActive = active;
    final latest = _latestIntent;
    if (latest != null) _latestIntent = latest.copyWith(active: active);
    if (_effectiveMode == EngineMode.rust && !_fallenBack) {
      if (_bridge != null) _submit(LifecycleEvent(active: active));
      return;
    }
    _shadowMonitors?.monitorOf(_connections)?.lifecycle(active);
    if (!active) {
      ++_legacySyncGen;
      final old = _sessions.values.toList();
      _sessions.clear();
      _rustEngines.clear();
      _legacyMeta.clear();
      unawaited(_releaseSessions(old));
      _notifySessionsChanged();
    } else if (_latestIntent case final resumed?) {
      unawaited(_syncLegacy(resumed));
    }
  }

  Future<void> clearLegacySessions() async {
    if (_disposed || (_effectiveMode == EngineMode.rust && !_fallenBack)) {
      return;
    }
    ++_legacySyncGen;
    final old = _sessions.values.toList();
    _sessions.clear();
    _rustEngines.clear();
    _legacyMeta.clear();
    _notifySessionsChanged();
    unawaited(_releaseSessions(old));
  }

  void resizeSlot(int slotIndex, Size physicalSize) {
    if (_disposed) return;
    if (!physicalSize.isFinite || physicalSize.isEmpty) return;
    final w = physicalSize.width.round().clamp(0, EngineLimits.maxDimension);
    final h = physicalSize.height.round().clamp(0, EngineLimits.maxDimension);
    if (w <= 0 || h <= 0) return;
    final box = (w, h);
    if (_boxBySlot[slotIndex] == box) return;
    _boxBySlot[slotIndex] = box;
    if (_effectiveMode == EngineMode.rust && !_fallenBack) {
      if (_sizedTextures && _bridge != null) {
        _submit(ResizeEvent(slot: slotIndex, width: w, height: h));
      }
      return;
    }
    _applyLegacyRenderBoxForSlot(slotIndex);
  }

  Future<void> refreshDiagnostics() async {
    if (_disposed || !_appActive) return;
    await Future.wait(
      _sessions.values.toList().map((session) => session.refreshDiagnostics()),
    );
  }

  void setAdaptiveEnabled(bool enabled) {
    if (_disposed || _adaptiveEnabled == enabled) return;
    _adaptiveEnabled = enabled;
    if (!enabled) {
      _adaptiveState = EngineAdaptiveState.disabled;
    }
    for (final attempt in _attempts.values) {
      attempt.resetDropTracking();
    }
    if (isRustActive && _bridge != null) {
      _submit(SetAdaptiveEvent(enabled: enabled));
    }
    _publishDiagnostics();
  }

  void reportAdaptiveMetrics({
    String? cameraId,
    int? droppedFrames,
    int? totalFrames,
    bool intentionalDrops = false,
    int? renderQueueP95Us,
    int? frameIntervalUs,
    bool networkIssue = false,
  }) {
    if (_disposed || !_adaptiveEnabled || !isRustActive || _bridge == null) {
      return;
    }
    EngineId? session;
    EngineId? generation;
    if (cameraId != null) {
      final attempt = _activeAttemptForCamera(cameraId);
      if (attempt == null || !attempt.ready) return;
      session = attempt.openTarget.session;
      generation = attempt.openTarget.generation;
    }
    _submit(
      MetricsEvent(
        session: session,
        generation: generation,
        droppedFrames: droppedFrames,
        totalFrames: totalFrames,
        intentionalDrops: intentionalDrops,
        renderQueueP95Us: renderQueueP95Us,
        frameIntervalUs: frameIntervalUs,
        networkIssue: networkIssue,
      ),
    );
  }

  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    ++_epoch;
    ++_legacySyncGen;
    final closeFutures = <Future<void>>[];
    final outputsSub = _outputsSub;
    final failuresSub = _failuresSub;
    _outputsSub = null;
    _failuresSub = null;
    if (outputsSub != null) closeFutures.add(outputsSub.cancel());
    if (failuresSub != null) closeFutures.add(failuresSub.cancel());

    final attempts = <Object, _RustAttempt>{
      for (final entry in _attempts.entries) entry.key: entry.value,
      for (final entry in _closingAttempts.entries) entry.key: entry.value,
    };
    _attempts.clear();
    _closingAttempts.clear();
    _seenOps.clear();
    _pendingOpens = 0;
    _migratingCameras.clear();
    for (final attempt in attempts.values) {
      attempt.closed = true;
      attempt.cancelSubscriptions();
      closeFutures.add(attempt.closePlayback());
    }
    closeFutures.addAll(_cameraDrains.values.toList());

    final bridge = _bridge;
    _bridge = null;
    if (bridge != null) closeFutures.add(bridge.shutdown());

    final sessions = _sessions.values.toList();
    _sessions.clear();
    _rustEngines.clear();
    _legacyMeta.clear();
    closeFutures.add(_releaseSessions(sessions));

    if (_effectiveMode == EngineMode.shadow) {
      final shadow = _shadowMonitors?.monitorOf(_connections);
      if (shadow != null) closeFutures.add(shadow.shutdown());
    }
    if (_ownsShadowMonitors) _shadowMonitors = null;

    _connections.dispose();
    await Future.wait(closeFutures);
    await Future.wait(_teardowns.values.toList());
    _diagnostics.dispose();
  }

  void _ensureBridgeStarted(MonitorLayoutIntent intent) {
    if (_bridge != null || _disposed || _fallenBack) return;
    final epoch = ++_epochCounter;
    _epoch = epoch;
    _publishDiagnostics();
    final bridge = _bridgeFactory != null
        ? _bridgeFactory(clock: _clock, latch: _fallbackLatch)
        : createEngineBridge(latch: _fallbackLatch, clock: _clock);
    _bridge = bridge;
    _outputsSub = bridge.outputs.listen((output) => _onOutput(epoch, output));
    _failuresSub = bridge.failures.listen((failure) {
      if (epoch == _epoch) _rollback(failure);
    });
    final config = EngineConfig(
      epoch: EngineId.of(epoch),
      firstFrameTimeoutMs: firstFrameTimeout.inMilliseconds,
      openTimeoutMs: firstFrameTimeout.inMilliseconds,
      closeTimeoutMs: closeTimeout.inMilliseconds,
      retryEnabled: retryEnabled,
      liveTuning: intent.liveTuning,
      sizedTextures: _sizedTextures,
      openCap: _flags.openCap,
      adaptive: _adaptiveEnabled,
      jitterSeed: EngineId.of(_jitterSeed),
    );
    unawaited(
      bridge.start(config).then((failure) {
        if (failure != null && epoch == _epoch && !_disposed) {
          _rollback(failure);
        }
      }),
    );
  }

  void _syncRust(MonitorLayoutIntent intent) {
    if (_disposed || _fallenBack) return;
    final firstStart = _bridge == null;
    _ensureBridgeStarted(intent);
    if (_fallenBack || _disposed) return;

    final lifecycleChanged = _appActive != intent.active;
    _appActive = intent.active;
    if ((firstStart && !intent.active) || lifecycleChanged) {
      _submit(LifecycleEvent(active: intent.active));
    }

    _updateSlotTracking(intent);
    final visibleCameraIds = <String>{};
    final visibleSlotsByCamera = <String, MonitorSlotIntent>{};
    final wireSlots = <EngineSlot>[];
    for (var i = 0; i < intent.slots.length; i++) {
      final slot = intent.slots[i];
      final id = slot.camera.id;
      final record = _obtainSource(slot, intent);
      wireSlots.add(
        EngineSlot(
          source: record.source,
          visible: slot.visible,
          hasSubStream: slot.hasSubStream,
          revision: EngineId.of(record.revision),
        ),
      );
      if (slot.visible) {
        visibleCameraIds.add(id);
        visibleSlotsByCamera.putIfAbsent(id, () => slot);
      }
    }

    var sessionsChanged = false;
    final removedSessions = <RtspSession>[];
    for (final id in _sessions.keys.toList()) {
      if (!visibleCameraIds.contains(id)) {
        final session = _sessions.remove(id);
        final engine = _rustEngines.remove(id);
        engine?.markDetached();
        if (session != null) removedSessions.add(session);
        sessionsChanged = true;
      }
    }
    if (removedSessions.isNotEmpty) {
      unawaited(_releaseSessions(removedSessions));
    }

    for (final entry in visibleSlotsByCamera.entries) {
      final id = entry.key;
      final slot = entry.value;
      final expectedMain = intent.useMainStreamFor(
        id,
        hasSubStream: slot.hasSubStream,
      );
      final existing = _rustEngines[id];
      if (existing == null) {
        late final _RustSessionEngine engine;
        final session = RtspSession.managed(
          camera: slot.camera,
          defaultPort: intent.defaultPort,
          bufferMs: intent.bufferMs,
          useMainStream: expectedMain,
          firstFrameTimeout: firstFrameTimeout,
          retryEnabled: retryEnabled,
          createEngine: (notify) => engine = _RustSessionEngine(
            controller: this,
            cameraId: id,
            camera: slot.camera,
            mainStream: expectedMain,
            notifyListeners: notify,
          ),
        );
        if (_metricsTrackFactory case final factory?) {
          session.attachMetrics(factory());
        }
        final record = _sourcesByCamera[id];
        final activeAttempt = _activeAttemptForCamera(id);
        if (activeAttempt != null || record?.lastView != null) {
          engine.reattach(
            attempt: activeAttempt,
            lastView: record?.lastView,
            expectedSession: record?.rustSessionId,
            background: record?.lastBackground ?? false,
            nowMs: _clock(),
          );
        }
        _sessions[id] = session;
        _rustEngines[id] = engine;
        sessionsChanged = true;
      } else {
        existing.updateCamera(slot.camera);
      }
    }

    final focusedId = intent.focusedCameraId;
    EngineId? focusSource;
    if (focusedId != null && visibleCameraIds.contains(focusedId)) {
      focusSource = _sourcesByCamera[focusedId]?.source;
    }
    for (final id in visibleCameraIds) {
      final record = _sourcesByCamera[id];
      if (record == null) continue;
      final background = focusSource != null && id != focusedId;
      final changed = record.lastBackground != background;
      record.lastBackground = background;
      final engine = _rustEngines[id];
      if (engine != null && !engine.disposed) {
        engine.setBackgroundFromEngine(background);
      }
      if (changed) {
        for (final attempt in _attempts.values) {
          if (attempt.source == record.source && !attempt.closed) {
            attempt.resetDropTracking();
          }
        }
      }
    }

    final settings = EngineLayoutSettings(
      profile: intent.admissionProfile,
      resourceMode: ShadowLayoutSpec.parseResourceMode(intent.resourceMode),
      defaultStreamMode: ShadowLayoutSpec.parseDefaultStreamMode(
        intent.defaultStreamMode,
      ),
      simpleMode: intent.simpleMode,
      desktop: intent.desktop,
      manualStream: intent.manualMainStream == null
          ? null
          : (intent.manualMainStream!
                ? EngineStreamKind.main
                : EngineStreamKind.sub),
      bufferMs: max(0, intent.bufferMs),
    );

    _submit(
      ReplaceLayoutEvent(
        pageRevision: EngineId.of(++_pageRevision),
        settings: settings,
        focus: focusSource,
        slots: wireSlots,
      ),
    );

    if (_sizedTextures) {
      for (var i = 0; i < intent.slots.length; i++) {
        final id = intent.slots[i].camera.id;
        final box = _boxBySlot[i] ?? _boxByCamera[id];
        if (box != null) {
          _submit(ResizeEvent(slot: i, width: box.$1, height: box.$2));
        }
      }
    }

    if (sessionsChanged) _notifySessionsChanged();
  }

  _SourceRecord _obtainSource(
    MonitorSlotIntent slot,
    MonitorLayoutIntent intent,
  ) {
    final id = slot.camera.id;
    final existing = _sourcesByCamera[id];
    if (existing == null) {
      final source = EngineId.of(_nextSourceId++);
      final record = _SourceRecord(
        source: source,
        cameraId: id,
        rawCamera: slot.rawCamera,
        effectiveCamera: slot.camera,
        defaultPort: intent.defaultPort,
        bufferMs: intent.bufferMs,
        hasSubStream: slot.hasSubStream,
        revisionOverride: slot.revisionOverride,
      );
      _sourcesByCamera[id] = record;
      _sourcesById[source] = record;
      return record;
    }
    existing.updateFrom(
      slot,
      defaultPort: intent.defaultPort,
      bufferMs: intent.bufferMs,
    );
    return existing;
  }

  void _onSessionRenderBox(String cameraId, Size physicalSize) {
    if (_disposed || !_sizedTextures) return;
    if (!physicalSize.isFinite || physicalSize.isEmpty) return;
    final w = physicalSize.width.round().clamp(0, EngineLimits.maxDimension);
    final h = physicalSize.height.round().clamp(0, EngineLimits.maxDimension);
    if (w <= 0 || h <= 0) return;
    final box = (w, h);
    if (_boxByCamera[cameraId] == box) return;
    _boxByCamera[cameraId] = box;
    if (_effectiveMode != EngineMode.rust || _fallenBack || _bridge == null) {
      return;
    }
    final indices = _slotsByCamera[cameraId];
    if (indices == null || indices.isEmpty) return;
    final slotIndex = indices.first;
    _boxBySlot[slotIndex] = box;
    _submit(ResizeEvent(slot: slotIndex, width: w, height: h));
  }

  void _updateSlotTracking(MonitorLayoutIntent intent) {
    final nextSlotCameraIds = <String>[];
    final nextSlotVisible = <bool>[];
    final nextSlotsByCamera = <String, List<int>>{};
    for (var i = 0; i < intent.slots.length; i++) {
      final slot = intent.slots[i];
      final id = slot.camera.id;
      nextSlotCameraIds.add(id);
      nextSlotVisible.add(slot.visible);
      if (i >= _slotCameraIds.length || _slotCameraIds[i] != id) {
        _boxBySlot.remove(i);
      }
      (nextSlotsByCamera[id] ??= []).add(i);
    }
    _boxBySlot.removeWhere((slotIndex, _) => slotIndex >= intent.slots.length);
    _slotCameraIds
      ..clear()
      ..addAll(nextSlotCameraIds);
    _slotVisible
      ..clear()
      ..addAll(nextSlotVisible);
    _slotsByCamera
      ..clear()
      ..addAll(nextSlotsByCamera);
  }

  Size? _largestVisibleBoxForCamera(String cameraId) {
    final indices = _slotsByCamera[cameraId];
    if (indices == null || indices.isEmpty) return null;
    int? maxW;
    int? maxH;
    for (final index in indices) {
      if (index >= _slotVisible.length || !_slotVisible[index]) continue;
      final box = _boxBySlot[index];
      if (box == null) continue;
      maxW = maxW == null ? box.$1 : max(maxW, box.$1);
      maxH = maxH == null ? box.$2 : max(maxH, box.$2);
    }
    if (maxW == null || maxH == null) return null;
    return Size(maxW.toDouble(), maxH.toDouble());
  }

  void _applyLegacyRenderBoxForSlot(int slotIndex) {
    if (slotIndex < 0 || slotIndex >= _slotCameraIds.length) return;
    final cameraId = _slotCameraIds[slotIndex];
    final size = _largestVisibleBoxForCamera(cameraId);
    if (size != null) {
      _sessions[cameraId]?.updateRenderBox(size);
    }
  }

  Future<void> _onSessionExplicitRetry(String cameraId) {
    if (_disposed) return Future.value();
    if (_fallenBack || _effectiveMode != EngineMode.rust) {
      if (!_appActive) return Future.value();
      final intent = _latestIntent;
      if (intent == null || !intent.active) return Future.value();
      final engine = _rustEngines[cameraId];
      if (engine == null || engine.disposed || engine.hasLegacy) {
        return Future.value();
      }
      final slot = _uniqueVisibleSlots(intent)
          .where((item) => item.camera.id == cameraId)
          .firstOrNull;
      if (slot == null) return Future.value();
      return _migrateCameraToLegacy(slot, intent, _legacySyncGen);
    }
    final engine = _rustEngines[cameraId];
    if (engine != null) {
      final currentStatus = engine.status.value;
      if (currentStatus == CameraPlaybackStatus.playing ||
          (currentStatus == CameraPlaybackStatus.connecting &&
              engine.playback != null)) {
        return Future.value();
      }
    }
    final record = _sourcesByCamera[cameraId];
    final intent = _latestIntent;
    if (record == null || intent == null) return Future.value();
    record.revision++;
    _syncRust(intent);
    return Future.value();
  }

  void _submit(EngineEvent event) {
    final bridge = _bridge;
    if (_disposed || _fallenBack || bridge == null) return;
    final epoch = _epoch;
    final admission = bridge.submit(event);
    if (admission == EngineAdmission.rejected &&
        !_disposed &&
        !_fallenBack &&
        epoch == _epoch) {
      _rollback(
        bridge.failure ??
            const EngineBridgeFailure(EngineFallbackReason.queueOverflow),
      );
    }
  }

  void _onOutput(int epoch, EngineStepOutput output) {
    if (_disposed || _fallenBack || epoch != _epoch) return;
    final closes = <CloseEffect>[];
    final opens = <OpenEffect>[];
    final budgets = <SetDecodeBudgetEffect>[];
    final textures = <SetTextureSizeEffect>[];
    final probes = <ProbeHealthEffect>[];
    PublishStateEffect? published;
    for (final effect in output.effects) {
      switch (effect) {
        case CloseEffect():
          closes.add(effect);
        case OpenEffect():
          opens.add(effect);
        case SetDecodeBudgetEffect():
          budgets.add(effect);
        case SetTextureSizeEffect():
          textures.add(effect);
        case ProbeHealthEffect():
          probes.add(effect);
        case PublishStateEffect():
          published = effect;
      }
    }
    for (final effect in closes) {
      _handleCloseEffect(epoch, effect);
    }
    for (final effect in opens) {
      _handleOpenEffect(epoch, effect);
    }
    for (final effect in budgets) {
      _handleBudgetEffect(epoch, effect);
    }
    for (final effect in textures) {
      _handleTextureEffect(epoch, effect);
    }
    for (final effect in probes) {
      _handleProbeEffect(epoch, effect);
    }
    if (published != null) {
      _handlePublishState(epoch, published);
    }
  }

  void _handleCloseEffect(int epoch, CloseEffect effect) {
    final target = effect.target;
    if (!_seenOps.add(target.op)) return;
    final key = (target.session, target.generation);
    final attempt = _attempts.remove(key);
    if (attempt == null) {
      if (!_closingAttempts.containsKey(key)) {
        _submit(ClosedEvent(target));
      }
      return;
    }
    attempt.closed = true;
    attempt.closeTarget = target;
    attempt.cancelSubscriptions();
    _sourcesById[attempt.source]?.lastBackground = false;
    final engine = _rustEngines[attempt.cameraId];
    if (engine != null && !engine.disposed) {
      engine.detachAttempt(
        attempt,
        reason: _appActive ? SessionEndReason.failure : SessionEndReason.pause,
      );
    }
    if (attempt.playback == null) {
      attempt.closeSent = true;
      _submit(ClosedEvent(target));
      return;
    }
    _closingAttempts[key] = attempt;
    unawaited(
      attempt.closePlayback().whenComplete(() {
        _closingAttempts.remove(key);
        if (!_disposed &&
            !_fallenBack &&
            epoch == _epoch &&
            !attempt.closeSent) {
          attempt.closeSent = true;
          _submit(ClosedEvent(target));
        }
      }),
    );
  }

  void _handleOpenEffect(int epoch, OpenEffect effect) {
    final target = effect.target;
    if (!_seenOps.add(target.op)) return;
    if (target.generation.isZero) return;
    final previousGen = _latestGenerationBySession[target.session];
    if (previousGen != null && target.generation.compareTo(previousGen) <= 0) {
      return;
    }
    final record = _sourcesById[effect.source];
    if (record == null) {
      _submit(EffectResultEvent(target, EngineEffectOutcome.missingConfig));
      return;
    }
    if (EngineId.of(record.revision) != effect.revision) {
      _submit(EffectResultEvent(target, EngineEffectOutcome.rejected));
      return;
    }
    final activeExisting = _activeAttemptForSession(target.session);
    if (activeExisting != null) return;
    final closingExisting = _closingAttemptForSession(target.session);
    if (closingExisting != null) return;

    _latestGenerationBySession[target.session] = target.generation;
    record.rustSessionId = target.session;
    record.lastBackground = _isBackgroundInIntent(record.cameraId);
    final attempt = _RustAttempt(
      epoch: epoch,
      openTarget: target,
      source: effect.source,
      cameraId: record.cameraId,
      revision: effect.revision,
      stream: effect.stream,
      options: effect.options,
      generationInt: int.tryParse(target.generation.decimal) ?? 0,
      startedAtMs: _clock(),
    );
    _attempts[(target.session, target.generation)] = attempt;
    final engine = _rustEngines[record.cameraId];
    if (engine != null && !engine.disposed) {
      engine.bindOpeningAttempt(attempt);
    }
    unawaited(_executeOpen(attempt));
  }

  Future<void> _executeOpen(_RustAttempt attempt) async {
    final target = attempt.openTarget;
    final key = (target.session, target.generation);
    bool isCurrent() =>
        !_disposed &&
        !_fallenBack &&
        attempt.epoch == _epoch &&
        !attempt.closed &&
        identical(_attempts[key], attempt);

    final intent = _latestIntent;
    if (!isCurrent() || intent == null) return;

    final ResolvedCameraOpen resolved;
    try {
      resolved = await intent.resolveOpen(attempt.cameraId);
    } on Object {
      if (isCurrent()) {
        _submit(EffectResultEvent(target, EngineEffectOutcome.missingSecret));
      }
      return;
    }
    if (!isCurrent()) return;

    final record = _sourcesById[attempt.source];
    if (record == null) {
      _submit(EffectResultEvent(target, EngineEffectOutcome.missingConfig));
      return;
    }
    if (EngineId.of(record.revision) != attempt.revision) {
      _submit(EffectResultEvent(target, EngineEffectOutcome.rejected));
      return;
    }
    if (resolved is ResolvedCameraFailed) {
      _submit(EffectResultEvent(target, resolved.outcome));
      return;
    }
    final ready = resolved as ResolvedCameraReady;

    final Uri uri;
    try {
      final stream = ready.camera.playbackStream(
        useMainStream: attempt.stream == EngineStreamKind.main,
      );
      uri = RtspStreamUri.build(
        host: stream.host ?? ready.camera.host,
        port: stream.port ?? ready.camera.effectivePort(ready.defaultPort),
        path: stream.path,
        username: ready.camera.username,
        password: ready.password,
      );
    } on FormatException {
      if (isCurrent()) {
        _submit(FailureEvent(target, EngineFailureKind.invalidAddress));
      }
      return;
    }

    final PlaybackAdapter playback;
    try {
      playback = _createPlaybackAdapter(
        resolveStream: () => uri,
        bufferSize: attempt.options.bufferBytes,
        timeout: null,
      );
    } on Object catch (exception) {
      if (isCurrent()) {
        _submit(FailureEvent(target, EngineFailureMapper.kindOf(exception)));
      }
      return;
    }
    if (!isCurrent()) {
      unawaited(playback.close());
      return;
    }
    attempt.playback = playback;

    try {
      await playback.prepare(liveTuning: attempt.options.liveTuning);
      if (!isCurrent()) return;
      playback.attachSurface();
      final engine = _rustEngines[attempt.cameraId];
      if (engine != null && !engine.disposed) {
        engine.surfaceAttached(attempt);
      }
      if (!isCurrent()) return;

      attempt.errorSub = playback.errors.listen((message) {
        if (!isCurrent()) return;
        if (attempt.ready && playback.playing) return;
        final kind = EngineFailureMapper.kindOf(message);
        if (!_isDecodeKind(kind)) attempt.terminalFailureSent = true;
        _submit(FailureEvent(target, kind));
      });
      attempt.positionSub = playback.positions.listen((position) {
        if (!isCurrent()) return;
        attempt.lastPositionMs = position.inMilliseconds;
      });
      attempt.playingSub = playback.playingEvents.listen((playing) {
        if (!isCurrent()) return;
        if (playing) {
          final currentEngine = _rustEngines[attempt.cameraId];
          if (currentEngine != null && !currentEngine.disposed) {
            currentEngine.reportPlaying(attempt);
          }
        }
      });

      final openingEngine = _rustEngines[attempt.cameraId];
      if (openingEngine != null && !openingEngine.disposed) {
        openingEngine.reportOpening(attempt);
      }
      await playback.open();
      if (!isCurrent() || attempt.terminalFailureSent) return;
      await playback.disableAudio();
      if (!isCurrent() || attempt.terminalFailureSent) return;
      _submit(OpenedEvent(target));

      await playback.waitForFirstFrame(
        isCurrent: () => isCurrent() && !attempt.terminalFailureSent,
        onSignal: () {
          if (!isCurrent() || attempt.terminalFailureSent) return;
          final currentEngine = _rustEngines[attempt.cameraId];
          if (currentEngine != null && !currentEngine.disposed) {
            currentEngine.reportFrameSignal(attempt);
          }
          final rect = playback.videoController?.rect.value;
          final width = playback.width;
          final height = playback.height;
          if (!hasRenderableFrame(
            videoRect: rect,
            videoWidth: width,
            videoHeight: height,
          )) {
            _submit(
              FirstFrameEvent(
                target,
                width: _clampedDim(width),
                height: _clampedDim(height),
                rectWidth: _rectDim(rect?.width),
                rectHeight: _rectDim(rect?.height),
              ),
            );
          }
        },
      );
      if (!isCurrent() || attempt.terminalFailureSent) return;

      final rect = playback.videoController?.rect.value;
      final width = playback.width;
      final height = playback.height;
      if (!hasRenderableFrame(
        videoRect: rect,
        videoWidth: width,
        videoHeight: height,
      )) {
        return;
      }
      attempt.firstFrameLatencyMs = max(0, _clock() - attempt.startedAtMs);
      _submit(
        FirstFrameEvent(
          target,
          width: _clampedDim(width),
          height: _clampedDim(height),
          rectWidth: _rectDim(rect?.width),
          rectHeight: _rectDim(rect?.height),
        ),
      );
    } on Object catch (exception) {
      if (!isCurrent() || attempt.terminalFailureSent) return;
      final kind = EngineFailureMapper.kindOf(exception);
      if (!_isDecodeKind(kind)) attempt.terminalFailureSent = true;
      _submit(FailureEvent(target, kind));
    }
  }

  bool _isBackgroundInIntent(String cameraId) {
    final focused = _latestIntent?.focusedCameraId;
    return focused != null &&
        focused != cameraId &&
        _sessions.containsKey(focused);
  }

  void _handleBudgetEffect(int epoch, SetDecodeBudgetEffect effect) {
    final target = effect.target;
    if (!_seenOps.add(target.op)) return;
    final key = (target.session, target.generation);
    final attempt = _attempts[key];
    final playback = attempt?.playback;
    if (attempt == null || attempt.closed || playback == null) return;
    final effectBackground = effect.skipFrame != EngineSkipFrame.normal;
    attempt.resetDropTracking();
    if (effectBackground == _isBackgroundInIntent(attempt.cameraId)) {
      _sourcesById[attempt.source]?.lastBackground = effectBackground;
      final engine = _rustEngines[attempt.cameraId];
      if (engine != null && !engine.disposed) {
        engine.setBackgroundFromEngine(effectBackground);
      }
    }
    unawaited(
      playback
          .applyDecodeBudget(effect.skipFrame.wire)
          .then(
            (applied) {
              if (_disposed ||
                  _fallenBack ||
                  epoch != _epoch ||
                  attempt.closed ||
                  !identical(_attempts[key], attempt)) {
                return;
              }
              attempt.resetDropTracking();
              _submit(
                EffectResultEvent(
                  target,
                  applied
                      ? EngineEffectOutcome.applied
                      : EngineEffectOutcome.rejected,
                ),
              );
            },
            onError: (Object _, StackTrace _) {
              if (_disposed ||
                  _fallenBack ||
                  epoch != _epoch ||
                  attempt.closed ||
                  !identical(_attempts[key], attempt)) {
                return;
              }
              attempt.resetDropTracking();
              _submit(EffectResultEvent(target, EngineEffectOutcome.rejected));
            },
          ),
    );
  }

  void _handleTextureEffect(int epoch, SetTextureSizeEffect effect) {
    final target = effect.target;
    if (!_seenOps.add(target.op)) return;
    final key = (target.session, target.generation);
    final attempt = _attempts[key];
    final playback = attempt?.playback;
    if (attempt == null || attempt.closed || playback == null) return;
    final renderSize = effect.size == null
        ? null
        : RtspRenderSize(effect.size!.width, effect.size!.height);
    attempt.enqueueTextureSize(
      renderSize,
      isCurrent: () =>
          !_disposed &&
          !_fallenBack &&
          epoch == _epoch &&
          !attempt.closed &&
          identical(_attempts[key], attempt),
      onApplied: (width, height) {
        final engine = _rustEngines[attempt.cameraId];
        if (engine != null && !engine.disposed) {
          engine.reportTextureSized(attempt, width: width, height: height);
        }
      },
    );
  }

  void _handleProbeEffect(int epoch, ProbeHealthEffect effect) {
    final target = effect.target;
    if (!_seenOps.add(target.op)) return;
    final key = (target.session, target.generation);
    final attempt = _attempts[key];
    final playback = attempt?.playback;
    if (attempt == null || attempt.closed || playback == null) return;
    unawaited(_executeProbe(epoch, key, attempt, playback, target));
  }

  Future<void> _executeProbe(
    int epoch,
    (EngineId, EngineId) key,
    _RustAttempt attempt,
    PlaybackAdapter playback,
    EngineTarget target,
  ) async {
    bool isCurrent() =>
        !_disposed &&
        !_fallenBack &&
        epoch == _epoch &&
        !attempt.closed &&
        identical(_attempts[key], attempt);

    final dropEpoch = attempt.dropBaselineEpoch;
    final HealthSample health;
    double? buffered;
    try {
      health = await playback.probeHealth();
      if (!isCurrent()) return;
      if (attempt.options.liveTuning) {
        buffered = await playback.probeLatency();
      }
    } on Object {
      return;
    }
    if (!isCurrent()) return;
    final videoPtsMs = health.videoPts != null && health.videoPts!.isFinite
        ? (health.videoPts! * 1000).round()
        : null;
    final inputBytesPerSecond =
        health.inputBytesPerSecond != null &&
            health.inputBytesPerSecond!.isFinite
        ? max(0, health.inputBytesPerSecond!.round())
        : null;
    final bufferedMs = buffered != null && buffered.isFinite
        ? max(0, (buffered * 1000).round())
        : null;
    _submit(
      SampleEvent(
        target,
        positionMs: attempt.lastPositionMs,
        playing: playback.playing,
        buffering: playback.buffering,
        videoPtsMs: videoPtsMs,
        inputBytesPerSecond: inputBytesPerSecond,
        endOfStream: playback.completed,
        bufferedMs: bufferedMs,
      ),
    );
    if (_adaptiveEnabled &&
        playback.supportsDiagnostics &&
        attempt.dropBaselineEpoch == dropEpoch) {
      await _collectAdaptiveSessionMetrics(
        attempt,
        playback,
        isCurrent,
        dropEpoch: dropEpoch,
      );
    }
  }

  Future<void> _collectAdaptiveSessionMetrics(
    _RustAttempt attempt,
    PlaybackAdapter playback,
    bool Function() isCurrent, {
    required int dropEpoch,
  }) async {
    if (!_adaptiveEnabled ||
        !isCurrent() ||
        attempt.dropBaselineEpoch != dropEpoch) {
      return;
    }
    if (_sourcesById[attempt.source]?.lastBackground ?? false) return;
    final PlaybackMetrics metrics;
    try {
      metrics = await playback.probeMetrics();
    } on Object {
      return;
    }
    if (!_adaptiveEnabled ||
        !isCurrent() ||
        attempt.dropBaselineEpoch != dropEpoch) {
      return;
    }
    if (_sourcesById[attempt.source]?.lastBackground ?? false) return;
    _rustEngines[attempt.cameraId]?.recordObservedMetrics(attempt, metrics);
    final sample = attempt.recordDropMetrics(
      nowMs: _clock(),
      decodeDrops: metrics.decodeDrops,
      renderDrops: metrics.renderDrops,
      nominalFps: playback.currentFramesPerSecond,
    );
    if (sample == null) return;
    final networkIssue =
        playback.buffering || !playback.playing || playback.completed;
    _submit(
      MetricsEvent(
        session: attempt.openTarget.session,
        generation: attempt.openTarget.generation,
        droppedFrames: sample.droppedFrames,
        totalFrames: sample.totalFrames,
        intentionalDrops: false,
        networkIssue: networkIssue,
      ),
    );
  }

  void _handlePublishState(int epoch, PublishStateEffect state) {
    if (_disposed || _fallenBack || epoch != _epoch) return;
    _pendingOpens = state.pendingOpens;
    var diagChanged = false;
    if (_recovery != state.recovery) {
      _recovery = state.recovery;
      diagChanged = true;
    }
    final nextAdaptive = _adaptiveEnabled
        ? state.adaptive
        : EngineAdaptiveState.disabled;
    if (_adaptiveState != nextAdaptive) {
      _adaptiveState = nextAdaptive;
      diagChanged = true;
    }
    if (diagChanged) {
      _publishDiagnostics();
    }
    final nowMs = _clock();
    final publishedSources = <EngineId>{};
    for (final view in state.sessions) {
      publishedSources.add(view.source);
      final latestGen = _latestGenerationBySession[view.session];
      if (latestGen != null && view.generation.compareTo(latestGen) < 0) {
        continue;
      }
      final record = _sourcesById[view.source];
      if (record == null) continue;
      record.rustSessionId = view.session;
      record.lastView = view;
      final attempt = _attempts[(view.session, view.generation)];
      if (attempt != null && !attempt.closed && view.ready) {
        attempt.ready = true;
      }
      final engine = _rustEngines[record.cameraId];
      if (engine == null || engine.disposed) continue;
      engine.applyPublishedView(view, attempt: attempt, nowMs: nowMs);
    }
    if (state.sessions.length < EngineLimits.maxSessions) {
      for (final record in _sourcesById.values) {
        if (!publishedSources.contains(record.source)) {
          record.lastView = null;
          record.lastBackground = false;
          if (_activeAttemptForCamera(record.cameraId) == null) {
            record.rustSessionId = null;
          }
        }
      }
    }
  }

  _RustAttempt? _activeAttemptForCamera(String cameraId) {
    _RustAttempt? latest;
    for (final attempt in _attempts.values) {
      if (attempt.cameraId == cameraId && !attempt.closed) {
        if (latest == null ||
            attempt.openTarget.generation.compareTo(
                  latest.openTarget.generation,
                ) >
                0) {
          latest = attempt;
        }
      }
    }
    return latest;
  }

  _RustAttempt? _activeAttemptForSession(EngineId session) {
    for (final attempt in _attempts.values) {
      if (attempt.openTarget.session == session && !attempt.closed) {
        return attempt;
      }
    }
    return null;
  }

  _RustAttempt? _closingAttemptForSession(EngineId session) {
    for (final attempt in _closingAttempts.values) {
      if (attempt.openTarget.session == session) {
        return attempt;
      }
    }
    return null;
  }

  void _rollback(EngineBridgeFailure failure) {
    if (_disposed || _fallenBack) return;
    _fallenBack = true;
    _fallbackLatch.trip(failure.reason);
    _fallbackReason = failure.reason;
    _fallbackStatus = failure.status;
    _effectiveMode = EngineMode.legacy;
    _recovery = false;
    _adaptiveState = EngineAdaptiveState.disabled;
    ++_epoch;
    _publishDiagnostics();

    final outputsSub = _outputsSub;
    final failuresSub = _failuresSub;
    _outputsSub = null;
    _failuresSub = null;
    unawaited(outputsSub?.cancel());
    unawaited(failuresSub?.cancel());

    final bridge = _bridge;
    _bridge = null;
    if (bridge != null) unawaited(bridge.shutdown());

    final allAttempts = <Object, _RustAttempt>{
      for (final entry in _attempts.entries) entry.key: entry.value,
      for (final entry in _closingAttempts.entries) entry.key: entry.value,
    };
    _attempts.clear();
    _closingAttempts.clear();
    _seenOps.clear();
    _pendingOpens = 0;
    _latestGenerationBySession.clear();
    for (final record in _sourcesById.values) {
      record.lastView = null;
      record.lastBackground = false;
      record.rustSessionId = null;
    }

    for (final attempt in allAttempts.values) {
      attempt.closed = true;
      attempt.cancelSubscriptions();
      final engine = _rustEngines[attempt.cameraId];
      if (engine != null && !engine.disposed) {
        engine.detachAttempt(attempt, reason: SessionEndReason.failure);
      }
      final closeFuture = attempt.closePlayback();
      _chainCameraDrain(attempt.cameraId, closeFuture);
    }

    final intent = _latestIntent;
    if (intent != null) {
      unawaited(_reconcileRollback(intent));
    }
  }

  void _chainCameraDrain(String cameraId, Future<void> closeFuture) {
    final previous = _cameraDrains[cameraId];
    late final Future<void> chained;
    chained = () async {
      if (previous != null) await previous;
      await closeFuture;
    }();
    _cameraDrains[cameraId] = chained;
    unawaited(
      chained.whenComplete(() {
        if (identical(_cameraDrains[cameraId], chained)) {
          _cameraDrains.remove(cameraId);
        }
      }),
    );
  }

  Future<void> _reconcileRollback(MonitorLayoutIntent intent) async {
    final generation = ++_legacySyncGen;
    _updateSlotTracking(intent);
    _configureLegacyCoordinator(intent);
    final visibleSlots = _uniqueVisibleSlots(intent);
    final visibleIds = {for (final slot in visibleSlots) slot.camera.id};

    final removed = <RtspSession>[];
    for (final id in _sessions.keys.toList()) {
      if (!visibleIds.contains(id)) {
        final session = _sessions.remove(id);
        _rustEngines.remove(id);
        _legacyMeta.remove(id);
        if (session != null) removed.add(session);
      }
    }
    if (removed.isNotEmpty) {
      unawaited(_releaseSessions(removed));
      _notifySessionsChanged();
    }

    if (!_appActive || !intent.active) {
      if (_legacySessionBuilder != null) {
        final existing = _sessions.values.toList();
        _sessions.clear();
        _rustEngines.clear();
        _legacyMeta.clear();
        await _releaseSessions(existing);
        _notifySessionsChanged();
      } else {
        for (final engine in _rustEngines.values) {
          engine.markPausedForRollback();
        }
      }
      return;
    }

    for (final slot in visibleSlots) {
      unawaited(_migrateCameraToLegacy(slot, intent, generation));
    }
  }

  Future<void> _migrateCameraToLegacy(
    MonitorSlotIntent slot,
    MonitorLayoutIntent intent,
    int generation,
  ) {
    final id = slot.camera.id;
    final inFlight = _migratingCameras[id];
    if (inFlight != null) return inFlight;
    late final Future<void> operation;
    operation = _runMigrateCameraToLegacy(slot, intent, generation)
        .whenComplete(() {
          if (identical(_migratingCameras[id], operation)) {
            _migratingCameras.remove(id);
          }
        });
    _migratingCameras[id] = operation;
    return operation;
  }

  Future<void> _runMigrateCameraToLegacy(
    MonitorSlotIntent slot,
    MonitorLayoutIntent intent,
    int generation,
  ) async {
    final id = slot.camera.id;
    final drain = _cameraDrains[id];
    if (drain != null) await drain;
    if (_disposed || !_appActive || generation != _legacySyncGen) return;

    final ResolvedCameraOpen resolved;
    try {
      resolved = await intent.resolveOpen(id);
    } on Object {
      if (_disposed || !_appActive || generation != _legacySyncGen) return;
      _rustEngines[id]?.markStaticError(
        EngineFailureMapper.messageFor(EngineFailureCause.missingSecret),
        authentication: true,
      );
      return;
    }
    if (_disposed || !_appActive || generation != _legacySyncGen) return;
    if (resolved is ResolvedCameraFailed) {
      final cause = switch (resolved.outcome) {
        EngineEffectOutcome.missingSecret => EngineFailureCause.missingSecret,
        EngineEffectOutcome.missingConfig => EngineFailureCause.missingConfig,
        _ => EngineFailureCause.effectRejected,
      };
      _rustEngines[id]?.markStaticError(
        EngineFailureMapper.messageFor(cause),
        authentication: EngineFailureMapper.isAuthenticationCause(cause),
      );
      return;
    }
    final ready = resolved as ResolvedCameraReady;
    final mainStream = intent.useMainStreamFor(
      id,
      hasSubStream: slot.hasSubStream,
    );
    final background =
        intent.focusedCameraId != null && intent.focusedCameraId != id;
    final priority = intent.focusedCameraId == id ? 10 : 0;

    if (_legacySessionBuilder != null) {
      final oldSession = _sessions.remove(id);
      _rustEngines.remove(id);
      if (oldSession != null) await _releaseSessions([oldSession]);
      if (_disposed || !_appActive || generation != _legacySyncGen) return;
      final session = _legacySessionBuilder(
        camera: ready.camera,
        password: ready.password,
        defaultPort: ready.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
        connectionCoordinator: _connections,
        connectionPriority: priority,
      );
      _sessions[id] = session;
      _legacyMeta[id] = _LegacySessionMeta(
        camera: ready.camera,
        password: ready.password,
        defaultPort: ready.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
      );
      if (_metricsTrackFactory case final factory?) {
        session.attachMetrics(factory());
      }
      if (_largestVisibleBoxForCamera(id) case final box?) {
        session.updateRenderBox(box);
      }
      unawaited(session.setBackground(background));
      _notifySessionsChanged();
      unawaited(session.start());
      return;
    }

    final existingEngine = _rustEngines[id];
    if (existingEngine != null && !existingEngine.disposed) {
      if (existingEngine.hasLegacy) return;
      final legacy = _buildLegacyEngine(
        camera: ready.camera,
        password: ready.password,
        defaultPort: ready.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
        liveTuning: intent.liveTuning,
        connectionPriority: priority,
        notifyListeners: existingEngine._notify,
      );
      existingEngine.adoptLegacy(
        legacy,
        camera: ready.camera,
        mainStream: mainStream,
        background: background,
      );
      if (_largestVisibleBoxForCamera(id) case final box?) {
        legacy.updateRenderBox(box);
      }
      _legacyMeta[id] = _LegacySessionMeta(
        camera: ready.camera,
        password: ready.password,
        defaultPort: ready.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
      );
      _notifySessionsChanged();
      unawaited(legacy.start());
      return;
    }

    final session = _createLegacySession(
      camera: ready.camera,
      password: ready.password,
      defaultPort: ready.defaultPort,
      bufferMs: intent.bufferMs,
      useMainStream: mainStream,
      liveTuning: intent.liveTuning,
      connectionPriority: priority,
    );
    _sessions[id] = session;
    _legacyMeta[id] = _LegacySessionMeta(
      camera: ready.camera,
      password: ready.password,
      defaultPort: ready.defaultPort,
      bufferMs: intent.bufferMs,
      useMainStream: mainStream,
    );
    if (_metricsTrackFactory case final factory?) {
      session.attachMetrics(factory());
    }
    if (_largestVisibleBoxForCamera(id) case final box?) {
      session.updateRenderBox(box);
    }
    unawaited(session.setBackground(background));
    _notifySessionsChanged();
    unawaited(session.start());
  }

  Future<void> _syncLegacy(MonitorLayoutIntent intent) async {
    if (_disposed) return;
    final lifecycleChanged = _appActive != intent.active;
    _appActive = intent.active;
    if (lifecycleChanged && _effectiveMode == EngineMode.shadow) {
      _shadowMonitors?.monitorOf(_connections)?.lifecycle(intent.active);
    }
    if (!_appActive) return;

    final generation = ++_legacySyncGen;
    _updateSlotTracking(intent);

    _configureLegacyCoordinator(intent);
    final shadowLayout = _effectiveMode == EngineMode.shadow
        ? intent.toShadowLayoutSpec()
        : null;
    if (shadowLayout != null) {
      _shadowMonitors?.configureLayout(_connections, shadowLayout);
    }

    final visibleSlots = _uniqueVisibleSlots(intent);
    final visibleIds = {for (final slot in visibleSlots) slot.camera.id};

    for (final entry in _sessions.entries) {
      unawaited(
        entry.value.setBackground(
          intent.focusedCameraId != null && entry.key != intent.focusedCameraId,
        ),
      );
    }

    final staleSessions = <RtspSession>[];
    for (final id in _sessions.keys.toList()) {
      if (!visibleIds.contains(id)) {
        final old = _sessions.remove(id);
        _rustEngines.remove(id);
        _legacyMeta.remove(id);
        if (old != null) staleSessions.add(old);
      }
    }
    unawaited(_releaseSessions(staleSessions));

    for (final slot in visibleSlots) {
      final id = slot.camera.id;
      final drain = _cameraDrains[id] ?? _teardowns[id];
      if (drain != null) {
        unawaited(
          _syncLegacySlotAfterDrain(
            slot,
            intent,
            generation,
            drain,
            shadowLayout,
          ),
        );
        continue;
      }
      await _syncLegacySlot(slot, intent, generation, shadowLayout);
      if (_disposed || !_appActive || generation != _legacySyncGen) return;
    }
    _notifySessionsChanged();
  }

  Future<void> _syncLegacySlotAfterDrain(
    MonitorSlotIntent slot,
    MonitorLayoutIntent intent,
    int generation,
    Future<void> drain,
    ShadowLayoutSpec? shadowLayout,
  ) async {
    await drain;
    if (_disposed || !_appActive || generation != _legacySyncGen) return;
    await _syncLegacySlot(slot, intent, generation, shadowLayout);
  }

  Future<void> _syncLegacySlot(
    MonitorSlotIntent slot,
    MonitorLayoutIntent intent,
    int generation,
    ShadowLayoutSpec? shadowLayout,
  ) async {
    final id = slot.camera.id;
    final ResolvedCameraOpen resolved;
    try {
      resolved = await intent.resolveOpen(id);
    } on Object {
      return;
    }
    if (_disposed || !_appActive || generation != _legacySyncGen) return;
    if (resolved is! ResolvedCameraReady) return;

    final mainStream = intent.useMainStreamFor(
      id,
      hasSubStream: slot.hasSubStream,
    );
    final existing = _sessions[id];
    final meta = _legacyMeta[id];
    if (existing != null &&
        meta != null &&
        _sameCamera(meta.camera, resolved.camera) &&
        meta.password == resolved.password &&
        meta.defaultPort == resolved.defaultPort &&
        meta.bufferMs == intent.bufferMs &&
        meta.useMainStream == mainStream) {
      existing.updateConnectionPriority(intent.focusedCameraId == id ? 10 : 0);
      if (_largestVisibleBoxForCamera(id) case final box?) {
        existing.updateRenderBox(box);
      }
      return;
    }
    if (existing != null) {
      _sessions.remove(id);
      _rustEngines.remove(id);
      _legacyMeta.remove(id);
      unawaited(_releaseSessions([existing]));
    }
    if (_teardowns[id] case final teardown?) {
      unawaited(
        _syncLegacySlotAfterDrain(
          slot,
          intent,
          generation,
          teardown,
          shadowLayout,
        ),
      );
      return;
    }
    final priority = intent.focusedCameraId == id ? 10 : 0;
    final RtspSession session;
    if (_legacySessionBuilder != null) {
      session = _legacySessionBuilder(
        camera: resolved.camera,
        password: resolved.password,
        defaultPort: resolved.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
        connectionCoordinator: _connections,
        connectionPriority: priority,
        shadowMonitors: _effectiveMode == EngineMode.shadow
            ? _shadowMonitors
            : null,
        shadowLayout: shadowLayout,
      );
    } else {
      session = _createLegacySession(
        camera: resolved.camera,
        password: resolved.password,
        defaultPort: resolved.defaultPort,
        bufferMs: intent.bufferMs,
        useMainStream: mainStream,
        liveTuning: intent.liveTuning,
        connectionPriority: priority,
        shadowMonitors: _effectiveMode == EngineMode.shadow
            ? _shadowMonitors
            : null,
        shadowLayout: shadowLayout,
      );
    }
    _sessions[id] = session;
    _legacyMeta[id] = _LegacySessionMeta(
      camera: resolved.camera,
      password: resolved.password,
      defaultPort: resolved.defaultPort,
      bufferMs: intent.bufferMs,
      useMainStream: mainStream,
    );
    if (_metricsTrackFactory case final factory?) {
      session.attachMetrics(factory());
    }
    if (_largestVisibleBoxForCamera(id) case final box?) {
      session.updateRenderBox(box);
    }
    unawaited(
      session.setBackground(
        intent.focusedCameraId != null && intent.focusedCameraId != id,
      ),
    );
    _notifySessionsChanged();
    unawaited(session.start());
  }

  void _configureLegacyCoordinator(MonitorLayoutIntent intent) {
    final constrained = intent.television || intent.resourceMode == 'light';
    _connections.configure(
      maxConcurrent: constrained ? 1 : 2,
      maxOpens: _flags.openCap && _effectiveMode != EngineMode.shadow
          ? (constrained ? 2 : 3)
          : null,
      spacing:
          _legacyConnectionSpacing ??
          Duration(
            milliseconds: intent.television
                ? 400
                : intent.resourceMode == 'light'
                ? 300
                : 180,
          ),
    );
  }

  PlaybackAdapter _createPlaybackAdapter({
    required Uri Function() resolveStream,
    required int bufferSize,
    required Duration? timeout,
  }) {
    if (_playbackBuilder case final builder?) {
      return builder(
        resolveStream: resolveStream,
        bufferSize: bufferSize,
        timeout: timeout,
      );
    }
    return LegacyPlaybackAdapter(
      factory: _playerFactory,
      resolveStream: resolveStream,
      timeout: timeout,
      bufferSize: bufferSize,
    );
  }

  LegacyMonitorEngine _buildLegacyEngine({
    required CameraDevice camera,
    required String? password,
    required int defaultPort,
    required int bufferMs,
    required bool useMainStream,
    required bool liveTuning,
    required int connectionPriority,
    required VoidCallback notifyListeners,
  }) => LegacyMonitorEngine(
    createPlayback: () => _createPlaybackAdapter(
      resolveStream: () {
        final stream = camera.playbackStream(useMainStream: useMainStream);
        return RtspStreamUri.build(
          host: stream.host ?? camera.host,
          port: stream.port ?? camera.effectivePort(defaultPort),
          path: stream.path,
          username: camera.username,
          password: password,
        );
      },
      bufferSize: RtspBufferPolicy.bytesFor(
        targetMilliseconds: bufferMs,
        mainStream: useMainStream,
      ),
      timeout: firstFrameTimeout,
    ),
    notifyListeners: notifyListeners,
    liveTuningEnabled: () => liveTuning,
    firstFrameTimeout: firstFrameTimeout,
    retryEnabled: retryEnabled,
    connectionCoordinator: _connections,
    connectionPriority: connectionPriority,
    closeTimeout: closeTimeout,
  );

  RtspSession _createLegacySession({
    required CameraDevice camera,
    required String? password,
    required int defaultPort,
    required int bufferMs,
    required bool useMainStream,
    required bool liveTuning,
    required int connectionPriority,
    ShadowMonitors? shadowMonitors,
    ShadowLayoutSpec? shadowLayout,
  }) {
    if (_playbackBuilder != null && shadowMonitors == null) {
      return RtspSession.managed(
        camera: camera,
        defaultPort: defaultPort,
        bufferMs: bufferMs,
        useMainStream: useMainStream,
        firstFrameTimeout: firstFrameTimeout,
        retryEnabled: retryEnabled,
        createEngine: (notify) => _buildLegacyEngine(
          camera: camera,
          password: password,
          defaultPort: defaultPort,
          bufferMs: bufferMs,
          useMainStream: useMainStream,
          liveTuning: liveTuning,
          connectionPriority: connectionPriority,
          notifyListeners: notify,
        ),
      );
    }
    return RtspSession(
      camera: camera,
      password: password,
      defaultPort: defaultPort,
      bufferMs: bufferMs,
      useMainStream: useMainStream,
      firstFrameTimeout: firstFrameTimeout,
      retryEnabled: retryEnabled,
      connectionCoordinator: _connections,
      connectionPriority: connectionPriority,
      playerFactory: _playerFactory,
      shadowMonitors: shadowMonitors,
      shadowLayout: shadowLayout,
    );
  }

  Future<void> _releaseSessions(List<RtspSession> sessions) =>
      Future.wait(sessions.map(_releaseSession));

  Future<void> _releaseSession(RtspSession session) {
    final id = session.camera.id;
    final previous = _teardowns[id];
    late final Future<void> pending;
    pending =
        () async {
          if (previous != null) await previous;
          await session.disposeSession();
        }().whenComplete(() {
          if (identical(_teardowns[id], pending)) _teardowns.remove(id);
        });
    _teardowns[id] = pending;
    return pending;
  }

  void _publishDiagnostics() {
    final activeAdaptive = isRustActive && _adaptiveEnabled;
    final snapshot = MonitorEngineDiagnostics(
      requestedMode: _flags.engine,
      effectiveMode: _effectiveMode,
      fallbackReason: _fallbackReason,
      fallbackStatus: _fallbackStatus,
      epoch: _epoch,
      recovery: _recovery,
      adaptiveEnabled: activeAdaptive,
      adaptiveStep: activeAdaptive
          ? _adaptiveState.step
          : EngineAdaptiveStep.none,
      adaptiveReason: activeAdaptive
          ? _adaptiveState.reason
          : EngineAdaptiveReason.none,
      suggestedPageSize: activeAdaptive
          ? _adaptiveState.suggestedPageSize
          : null,
    );
    if (_diagnostics.value == snapshot) return;
    _diagnostics.value = snapshot;
    lastDiagnostics.value = snapshot;
    _onDiagnosticsChanged?.call(snapshot);
  }

  void _notifySessionsChanged() {
    if (!_disposed) _onSessionsChanged?.call();
  }

  static List<MonitorSlotIntent> _uniqueVisibleSlots(
    MonitorLayoutIntent intent,
  ) {
    final seen = <String>{};
    final result = <MonitorSlotIntent>[];
    for (final slot in intent.slots) {
      if (!slot.visible) continue;
      if (seen.add(slot.camera.id)) result.add(slot);
    }
    return result;
  }

  static bool _isDecodeKind(EngineFailureKind kind) => switch (kind) {
    EngineFailureKind.unsupportedCodec ||
    EngineFailureKind.codecFailure ||
    EngineFailureKind.malformedStream => true,
    _ => false,
  };

  static int _clampedDim(int? value) => value == null || value <= 0
      ? 0
      : value.clamp(0, EngineLimits.maxDimension);

  static int _rectDim(double? value) {
    if (value == null || !value.isFinite || value <= 0) return 0;
    if (value > 1.0 && value < 2.0) return 2;
    return value.floor().clamp(0, EngineLimits.maxDimension);
  }
}

final class _LegacySessionMeta {
  const _LegacySessionMeta({
    required this.camera,
    required this.password,
    required this.defaultPort,
    required this.bufferMs,
    required this.useMainStream,
  });

  final CameraDevice camera;
  final String? password;
  final int defaultPort;
  final int bufferMs;
  final bool useMainStream;
}

final class _SourceRecord {
  _SourceRecord({
    required this.source,
    required this.cameraId,
    required this.rawCamera,
    required this.effectiveCamera,
    required this.defaultPort,
    required this.bufferMs,
    required this.hasSubStream,
    this.revisionOverride,
  });

  final EngineId source;
  final String cameraId;
  int revision = 1;
  CameraDevice rawCamera;
  CameraDevice effectiveCamera;
  int defaultPort;
  int bufferMs;
  bool hasSubStream;
  int? revisionOverride;
  EngineId? rustSessionId;
  EngineSessionView? lastView;
  bool lastBackground = false;

  void updateFrom(
    MonitorSlotIntent slot, {
    required int defaultPort,
    required int bufferMs,
  }) {
    final connectionChanged =
        !_sameCamera(effectiveCamera, slot.camera) ||
        this.defaultPort != defaultPort ||
        this.bufferMs != bufferMs ||
        hasSubStream != slot.hasSubStream ||
        revisionOverride != slot.revisionOverride ||
        (rawCamera.thumbnailCapturedAt != null &&
            slot.rawCamera.thumbnailCapturedAt == null);
    rawCamera = slot.rawCamera;
    effectiveCamera = slot.camera;
    this.defaultPort = defaultPort;
    this.bufferMs = bufferMs;
    hasSubStream = slot.hasSubStream;
    revisionOverride = slot.revisionOverride;
    if (connectionChanged) revision++;
  }
}

final class _RustAttempt {
  _RustAttempt({
    required this.epoch,
    required this.openTarget,
    required this.source,
    required this.cameraId,
    required this.revision,
    required this.stream,
    required this.options,
    required this.generationInt,
    required this.startedAtMs,
  });

  final int epoch;
  final EngineTarget openTarget;
  final EngineId source;
  final String cameraId;
  final EngineId revision;
  final EngineStreamKind stream;
  final EngineOpenOptions options;
  final int generationInt;
  final int startedAtMs;

  PlaybackAdapter? playback;
  StreamSubscription<String>? errorSub;
  StreamSubscription<Duration>? positionSub;
  StreamSubscription<bool>? playingSub;
  int? lastPositionMs;
  int? firstFrameLatencyMs;
  bool ready = false;
  bool closed = false;
  bool closeSent = false;
  bool terminalFailureSent = false;
  EngineTarget? closeTarget;
  Future<void>? _closingPlayback;
  RtspRenderSize? _pendingTextureSize;
  bool _hasPendingTextureSize = false;
  bool _applyingTextureSize = false;
  int? _lastMetricsAtMs;
  int? _lastDecodeDrops;
  int? _lastRenderDrops;
  int _dropBaselineEpoch = 0;

  int get dropBaselineEpoch => _dropBaselineEpoch;

  void resetDropTracking() {
    _dropBaselineEpoch++;
    _lastMetricsAtMs = null;
    _lastDecodeDrops = null;
    _lastRenderDrops = null;
  }

  DropSample? recordDropMetrics({
    required int nowMs,
    required MetricValue<int> decodeDrops,
    required MetricValue<int> renderDrops,
    required double? nominalFps,
  }) {
    final step = advanceDropWindow(
      DropWindowState(
        decodeDrops: _lastDecodeDrops,
        renderDrops: _lastRenderDrops,
        atMs: _lastMetricsAtMs,
      ),
      nowMs: nowMs,
      decodeDrops: decodeDrops,
      renderDrops: renderDrops,
      nominalFps: nominalFps,
    );
    _lastDecodeDrops = step.next.decodeDrops;
    _lastRenderDrops = step.next.renderDrops;
    _lastMetricsAtMs = step.next.atMs;
    return step.sample;
  }

  void cancelSubscriptions() {
    final err = errorSub;
    final pos = positionSub;
    final play = playingSub;
    errorSub = null;
    positionSub = null;
    playingSub = null;
    if (err != null) unawaited(err.cancel());
    if (pos != null) unawaited(pos.cancel());
    if (play != null) unawaited(play.cancel());
  }

  Future<void> closePlayback() {
    final current = playback;
    if (current == null) return Future.value();
    return _closingPlayback ??= () async {
      current.releaseDecodeBudget();
      await current.close();
    }();
  }

  void enqueueTextureSize(
    RtspRenderSize? size, {
    required bool Function() isCurrent,
    required void Function(int width, int height) onApplied,
  }) {
    _pendingTextureSize = size;
    _hasPendingTextureSize = true;
    if (_applyingTextureSize) return;
    _applyingTextureSize = true;
    unawaited(_drainTextureSizes(isCurrent: isCurrent, onApplied: onApplied));
  }

  Future<void> _drainTextureSizes({
    required bool Function() isCurrent,
    required void Function(int width, int height) onApplied,
  }) async {
    try {
      while (_hasPendingTextureSize && isCurrent()) {
        final target = _pendingTextureSize;
        _hasPendingTextureSize = false;
        final current = playback;
        if (current == null) return;
        try {
          await current.setTextureSize(target);
        } on Object {
          continue;
        }
        if (!isCurrent()) return;
        onApplied(
          target?.width ?? current.width ?? 0,
          target?.height ?? current.height ?? 0,
        );
      }
    } finally {
      _applyingTextureSize = false;
    }
  }
}

final class _RustSessionEngine extends MonitorEngine {
  _RustSessionEngine({
    required this._controller,
    required this._cameraId,
    required this._camera,
    required this._mainStream,
    required this._notifyListeners,
  });

  final MonitorController _controller;
  final String _cameraId;
  final VoidCallback _notifyListeners;
  CameraDevice _camera;
  bool _mainStream;
  _RustAttempt? _attempt;
  LegacyMonitorEngine? _legacy;
  int _generation = 0;
  int _reconnectAttempts = 0;
  int? _firstFrameLatencyMs;
  Duration? _nextRetryDelay;
  String? _hardwareDecoder;
  int? _droppedFrames;
  bool _background = false;
  Size? _renderBox;
  SessionMetricsTrack _metrics = SessionMetricsTrack.disabled;
  bool _disposed = false;
  bool _detached = false;
  int? _readyMetricsGeneration;

  bool get disposed => _disposed;
  bool get hasLegacy => _legacy != null;

  @override
  CameraDevice? get currentCamera => _legacy?.currentCamera ?? _camera;

  @override
  bool? get currentMainStream => _legacy?.currentMainStream ?? _mainStream;

  @override
  PlaybackAdapter? get playback =>
      _legacy != null ? _legacy!.playback : _attempt?.playback;

  @override
  int get generation => _legacy?.generation ?? _generation;

  @override
  int get reconnectAttempts => _legacy?.reconnectAttempts ?? _reconnectAttempts;

  @override
  int? get firstFrameLatencyMs =>
      _legacy?.firstFrameLatencyMs ?? _firstFrameLatencyMs;

  @override
  Duration? get nextRetryDelay => _legacy?.nextRetryDelay ?? _nextRetryDelay;

  @override
  String? get hardwareDecoder => _legacy?.hardwareDecoder ?? _hardwareDecoder;

  @override
  int? get droppedFrames => _legacy?.droppedFrames ?? _droppedFrames;

  @override
  bool get isBackground => _legacy?.isBackground ?? _background;

  @override
  bool get authenticationFailed =>
      _legacy?.authenticationFailed ?? super.authenticationFailed;

  @override
  set authenticationFailed(bool value) {
    if (_legacy case final legacy?) {
      legacy.authenticationFailed = value;
    } else {
      super.authenticationFailed = value;
    }
  }

  void updateCamera(CameraDevice camera) {
    _camera = camera;
  }

  void markDetached() {
    _detached = true;
    _attempt = null;
  }

  void reattach({
    required _RustAttempt? attempt,
    required EngineSessionView? lastView,
    required EngineId? expectedSession,
    required bool background,
    required int nowMs,
  }) {
    if (_disposed || _legacy != null) return;
    _background = background;
    if (attempt != null && !attempt.closed) {
      _attempt = attempt;
      _generation = attempt.generationInt;
      _mainStream = attempt.stream == EngineStreamKind.main;
      _firstFrameLatencyMs = attempt.firstFrameLatencyMs;
      final matchingView =
          lastView != null &&
          lastView.session == attempt.openTarget.session &&
          lastView.generation == attempt.openTarget.generation;
      if (matchingView) {
        applyPublishedView(lastView, attempt: attempt, nowMs: nowMs);
        return;
      }
      final currentPlayback = attempt.playback;
      final videoController = currentPlayback?.videoController;
      final renderable =
          videoController != null &&
          hasRenderableFrame(
            videoRect: videoController.rect.value,
            videoWidth: currentPlayback?.width,
            videoHeight: currentPlayback?.height,
          );
      if (attempt.ready && renderable) {
        status.value = CameraPlaybackStatus.playing;
        firstFrameRendered.value = true;
        _readyMetricsGeneration = attempt.generationInt;
        _metrics.ready(
          attempt.generationInt,
          inputWidth: currentPlayback?.width,
          inputHeight: currentPlayback?.height,
        );
      } else if (currentPlayback?.playing == true) {
        status.value = CameraPlaybackStatus.playing;
      } else {
        status.value = CameraPlaybackStatus.connecting;
      }
      _notify();
      return;
    }
    if (lastView != null &&
        (expectedSession == null || lastView.session == expectedSession)) {
      applyPublishedView(lastView, attempt: null, nowMs: nowMs);
    }
  }

  void bindOpeningAttempt(_RustAttempt attempt) {
    if (_disposed || _legacy != null) return;
    _attempt = attempt;
    _generation = attempt.generationInt;
    _mainStream = attempt.stream == EngineStreamKind.main;
    _hardwareDecoder = null;
    _droppedFrames = null;
    _readyMetricsGeneration = null;
    firstFrameRendered.value = false;
    _metrics.requested(attempt.generationInt);
    _metrics.admitted(attempt.generationInt);
    _notify();
  }

  void surfaceAttached(_RustAttempt attempt) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _notify();
  }

  void reportOpening(_RustAttempt attempt) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _metrics.opening(attempt.generationInt);
  }

  void reportPlaying(_RustAttempt attempt) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _metrics.playing(attempt.generationInt);
  }

  void reportFrameSignal(_RustAttempt attempt) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _metrics.frameSignal(attempt.generationInt);
  }

  void reportTextureSized(
    _RustAttempt attempt, {
    required int width,
    required int height,
  }) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _metrics.textureSized(attempt.generationInt, width: width, height: height);
  }

  void setBackgroundFromEngine(bool background) {
    if (_disposed || _legacy != null || _background == background) return;
    _background = background;
    _notify();
  }

  void detachAttempt(_RustAttempt attempt, {required SessionEndReason reason}) {
    if (_disposed || _legacy != null || !identical(_attempt, attempt)) return;
    _attempt = null;
    _metrics.ended(reason);
    firstFrameRendered.value = false;
    _notify();
  }

  void applyPublishedView(
    EngineSessionView view, {
    required _RustAttempt? attempt,
    required int nowMs,
  }) {
    if (_disposed || _legacy != null) return;
    var changed = false;
    final viewGen = int.tryParse(view.generation.decimal) ?? _generation;
    if (viewGen >= _generation && viewGen != _generation) {
      _generation = viewGen;
      changed = true;
    }
    final currentAttempt = _attempt;
    final effectiveStream =
        currentAttempt != null &&
            !currentAttempt.closed &&
            identical(currentAttempt, attempt)
        ? currentAttempt.stream
        : view.stream;
    final nextMain = effectiveStream == EngineStreamKind.main;
    if (_mainStream != nextMain) {
      _mainStream = nextMain;
      changed = true;
    }
    if (_reconnectAttempts != view.reconnects) {
      _reconnectAttempts = view.reconnects;
      changed = true;
    }
    final nextDelay = view.retryAtMs == null
        ? null
        : Duration(milliseconds: max(0, view.retryAtMs! - nowMs));
    if (_nextRetryDelay != nextDelay) {
      _nextRetryDelay = nextDelay;
      changed = true;
    }
    final nextStatus = switch (view.status) {
      EngineSessionStatus.idle => CameraPlaybackStatus.idle,
      EngineSessionStatus.paused => CameraPlaybackStatus.paused,
      EngineSessionStatus.connecting => CameraPlaybackStatus.connecting,
      EngineSessionStatus.reconnecting => CameraPlaybackStatus.reconnecting,
      EngineSessionStatus.playing => CameraPlaybackStatus.playing,
      EngineSessionStatus.error => CameraPlaybackStatus.error,
    };
    if (status.value != nextStatus) {
      status.value = nextStatus;
      changed = true;
    }

    final clearError =
        nextStatus == CameraPlaybackStatus.playing ||
        nextStatus == CameraPlaybackStatus.idle ||
        nextStatus == CameraPlaybackStatus.paused ||
        (nextStatus == CameraPlaybackStatus.connecting && view.failure == null);
    final nextError = clearError || view.failure == null
        ? null
        : EngineFailureMapper.messageFor(view.failure!);
    final nextAuthFailed =
        !clearError &&
        view.failure != null &&
        EngineFailureMapper.isAuthenticationCause(view.failure!);
    if (error.value != nextError) {
      error.value = nextError;
      changed = true;
    }
    if (super.authenticationFailed != nextAuthFailed) {
      super.authenticationFailed = nextAuthFailed;
      changed = true;
    }

    final currentPlayback = currentAttempt?.playback;
    final videoController = currentPlayback?.videoController;
    final renderable =
        videoController != null &&
        hasRenderableFrame(
          videoRect: videoController.rect.value,
          videoWidth: currentPlayback?.width,
          videoHeight: currentPlayback?.height,
        );
    final matchingLiveAttempt =
        currentAttempt != null &&
        !currentAttempt.closed &&
        identical(currentAttempt, attempt) &&
        renderable;
    final nextReady = view.ready && matchingLiveAttempt;
    if (nextReady && _readyMetricsGeneration != currentAttempt.generationInt) {
      _readyMetricsGeneration = currentAttempt.generationInt;
      _firstFrameLatencyMs = currentAttempt.firstFrameLatencyMs;
      _metrics.ready(
        currentAttempt.generationInt,
        inputWidth: currentAttempt.playback?.width,
        inputHeight: currentAttempt.playback?.height,
      );
      changed = true;
    }
    if (firstFrameRendered.value != nextReady) {
      firstFrameRendered.value = nextReady;
      changed = true;
    }
    if (changed) _notify();
  }

  void markPausedForRollback() {
    if (_disposed || _legacy != null) return;
    _attempt = null;
    firstFrameRendered.value = false;
    status.value = CameraPlaybackStatus.paused;
    _nextRetryDelay = null;
    _notify();
  }

  void markStaticError(String message, {bool authentication = false}) {
    if (_disposed || _legacy != null) return;
    _attempt = null;
    firstFrameRendered.value = false;
    super.authenticationFailed = authentication;
    error.value = message;
    status.value = CameraPlaybackStatus.error;
    _nextRetryDelay = null;
    _notify();
  }

  void adoptLegacy(
    LegacyMonitorEngine legacy, {
    required CameraDevice camera,
    required bool mainStream,
    required bool background,
  }) {
    if (_disposed) {
      unawaited(legacy.disposeSession());
      return;
    }
    _attempt = null;
    _camera = camera;
    _mainStream = mainStream;
    _background = background;
    _legacy = legacy;
    legacy.attachMetrics(_metrics);
    legacy.status.addListener(_syncLegacyStatus);
    legacy.error.addListener(_syncLegacyError);
    legacy.firstFrameRendered.addListener(_syncLegacyFirstFrame);
    _syncLegacyStatus();
    _syncLegacyError();
    _syncLegacyFirstFrame();
    if (_renderBox case final box?) legacy.updateRenderBox(box);
    unawaited(legacy.setBackground(background));
    _notify();
  }

  void _syncLegacyStatus() {
    final legacy = _legacy;
    if (!_disposed && legacy != null && status.value != legacy.status.value) {
      status.value = legacy.status.value;
    }
  }

  void _syncLegacyError() {
    final legacy = _legacy;
    if (!_disposed && legacy != null && error.value != legacy.error.value) {
      error.value = legacy.error.value;
    }
  }

  void _syncLegacyFirstFrame() {
    final legacy = _legacy;
    if (!_disposed &&
        legacy != null &&
        firstFrameRendered.value != legacy.firstFrameRendered.value) {
      firstFrameRendered.value = legacy.firstFrameRendered.value;
    }
  }

  @override
  void attachMetrics(SessionMetricsTrack metrics) {
    if (_disposed) return;
    _metrics = metrics;
    if (_legacy case final legacy?) {
      legacy.attachMetrics(metrics);
    } else {
      metrics.bindSampler(_sampleMetrics);
    }
  }

  Future<void> _sampleMetrics() async {
    final metrics = _metrics;
    if (!metrics.enabled || _disposed || _legacy != null) return;
    final attempt = _attempt;
    final playback = attempt?.playback;
    final live = firstFrameRendered.value && attempt != null && !attempt.closed;
    final generation = _generation;

    final sample = await (live ? playback?.probeMetrics() : null);
    if (_disposed ||
        _legacy != null ||
        !identical(_attempt, attempt) ||
        generation != _generation) {
      return;
    }
    if (sample != null && attempt != null) {
      recordObservedMetrics(attempt, sample);
    }
    MetricValue<int> dimension(int? value) => !live
        ? const MetricUnknown()
        : value == null || value <= 0
        ? const MetricUnavailable()
        : MetricKnown(value);
    metrics.sample(
      SessionProbe(
        generation: generation,
        active: live,
        reconnects: _reconnectAttempts,
        inputWidth: dimension(playback?.width),
        inputHeight: dimension(playback?.height),
        decoder: sample?.decoder ?? const MetricUnknown(),
        decodeDrops: sample?.decodeDrops ?? const MetricUnknown(),
        renderDrops: sample?.renderDrops ?? const MetricUnknown(),
        textureId: sample?.textureId ?? const MetricUnknown(),
        nominalFps: !live
            ? const MetricUnknown()
            : switch (playback?.currentFramesPerSecond) {
                final double fps => MetricKnown(fps),
                _ => const MetricUnavailable(),
              },
        estimatedVfFps: sample?.estimatedVfFps ?? const MetricUnknown(),
        networkIssue: live
            ? playback != null &&
                  (playback.buffering ||
                      !playback.playing ||
                      playback.completed)
            : null,
        background:
            _controller._sourcesById[attempt?.source]?.lastBackground ?? false,
        mpvOptions: sample?.mpvOptions,
      ),
    );
  }

  @override
  Future<void> setBackground(bool background) {
    if (_disposed) return Future.value();
    _background = background;
    if (_legacy case final legacy?) return legacy.setBackground(background);
    return Future.value();
  }

  void recordObservedMetrics(_RustAttempt attempt, PlaybackMetrics metrics) {
    if (_disposed || !identical(_attempt, attempt)) return;
    if (metrics.decoder case MetricKnown<String>(:final value)) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty) _hardwareDecoder = trimmed;
    }
    final decode = metrics.decodeDrops;
    final render = metrics.renderDrops;
    if (decode is MetricKnown<int> || render is MetricKnown<int>) {
      final decodeValue = decode is MetricKnown<int> ? decode.value : 0;
      final renderValue = render is MetricKnown<int> ? render.value : 0;
      if (decodeValue >= 0 && renderValue >= 0) {
        _droppedFrames = decodeValue + renderValue;
      }
    }
  }

  @override
  Future<void> refreshDiagnostics() async {
    if (_disposed) return;
    if (_legacy case final legacy?) {
      await legacy.refreshDiagnostics();
      return;
    }
    final attempt = _attempt;
    final current = attempt?.playback;
    if (attempt == null ||
        attempt.closed ||
        current == null ||
        !current.supportsDiagnostics ||
        !firstFrameRendered.value) {
      return;
    }
    final decoder = await current.readHardwareDecoder();
    if (_disposed || !identical(_attempt, attempt)) return;
    _hardwareDecoder = decoder;
    final dropped = await current.readDroppedFrames();
    if (!_disposed && identical(_attempt, attempt)) _droppedFrames = dropped;
  }

  @override
  void updateConnectionPriority(int priority) =>
      _legacy?.updateConnectionPriority(priority);

  @override
  void updateRenderBox(Size physicalSize) {
    if (_disposed || !physicalSize.isFinite || physicalSize.isEmpty) return;
    _renderBox = physicalSize;
    if (_legacy case final legacy?) {
      legacy.updateRenderBox(physicalSize);
      return;
    }
    if (!_detached) _controller._onSessionRenderBox(_cameraId, physicalSize);
  }

  @override
  Future<void> start() {
    if (_disposed) return Future.value();
    if (_legacy case final legacy?) return legacy.start();
    if (!_detached) return _controller._onSessionExplicitRetry(_cameraId);
    return Future.value();
  }

  @override
  Future<void> pause() {
    if (_disposed) return Future.value();
    if (_legacy case final legacy?) return legacy.pause();
    return Future.value();
  }

  @override
  Future<void> disposeSession() async {
    if (_disposed) return;
    _disposed = true;
    _attempt = null;
    final legacy = _legacy;
    _legacy = null;
    if (legacy != null) {
      legacy.status.removeListener(_syncLegacyStatus);
      legacy.error.removeListener(_syncLegacyError);
      legacy.firstFrameRendered.removeListener(_syncLegacyFirstFrame);
      await legacy.disposeSession();
      legacy.status.dispose();
      legacy.error.dispose();
      legacy.firstFrameRendered.dispose();
    } else {
      _metrics.close();
    }
    status.value = CameraPlaybackStatus.idle;
  }

  void _notify() {
    if (!_disposed) _notifyListeners();
  }
}

final class _BoundedOpSet {
  static const int _capacity = 4096;
  final LinkedHashSet<EngineId> _entries = LinkedHashSet();

  bool add(EngineId op) {
    if (!_entries.add(op)) return false;
    while (_entries.length > _capacity) {
      _entries.remove(_entries.first);
    }
    return true;
  }

  void clear() => _entries.clear();
}

bool _sameCamera(CameraDevice left, CameraDevice right) =>
    left.id == right.id &&
    left.name == right.name &&
    left.host == right.host &&
    left.port == right.port &&
    left.username == right.username &&
    left.mainPath == right.mainPath &&
    left.subPath == right.subPath &&
    left.selectedPath == right.selectedPath &&
    left.selectedChannelId == right.selectedChannelId &&
    listEquals(left.channels, right.channels) &&
    left.useGlobalCredentials == right.useGlobalCredentials;
