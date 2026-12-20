import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../../../app/state/app_store.dart';
import '../../../features/camera_catalog/domain/camera_device.dart';
import '../../camera_catalog/presentation/camera_picker.dart';
import '../../../features/layouts/domain/layout_preset.dart';
import '../../settings/application/engine_diagnostics_source.dart';
import '../application/diagnostics/session_metrics.dart';
import '../application/engine/bridge/engine_bridge.dart';
import '../application/engine/bridge/engine_envelope.dart';
import '../application/engine/engine_diagnostics.dart';
import '../application/engine/engine_flags.dart';
import '../application/engine/legacy_player_factory.dart';
import '../application/engine/monitor_controller.dart';
import '../application/engine/shadow_monitor.dart';
import '../application/rtsp_session.dart';
import '../application/rtsp_connection_coordinator.dart';
import '../domain/rtsp_live_tuning.dart';
import '../domain/stream_selection_policy.dart';
import '../domain/monitor_paging_policy.dart';
import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../../../shared/platform/device_environment.dart';
import 'widgets/monitor_camera_tile.dart';
import 'widgets/monitor_camera_viewport.dart';

typedef MonitorSessionFactory = RtspSession Function({
  required CameraDevice camera,
  required String? password,
  required int defaultPort,
  required int bufferMs,
  required bool useMainStream,
  required RtspConnectionCoordinator connectionCoordinator,
  required int connectionPriority,
});

class MonitorPage extends StatefulWidget {
  const MonitorPage({
    required this.onExit,
    required this.onConfigure,
    this.onOpenLayouts,
    this.sessionFactory = RtspSession.new,
    this.now = DateTime.now,
    this.metricsFactory = SessionMetrics.fromEnvironment,
    this.engineFlags,
    this.bridgeFactory,
    this.playerFactory = const LegacyPlayerFactory(),
    this.engineClock,
    this.fallbackLatch,
    this.shadowMonitors,
    this.onDiagnostics,
    this.engineRecovery,
    super.key,
  });

  final VoidCallback onExit;
  final VoidCallback onConfigure;
  final VoidCallback? onOpenLayouts;
  final MonitorSessionFactory sessionFactory;
  final DateTime Function() now;
  final SessionMetrics Function() metricsFactory;
  final EngineFlags? engineFlags;
  final EngineBridgeBuilder? bridgeFactory;
  final LegacyPlayerFactory playerFactory;
  final EngineClock? engineClock;
  final EngineFallbackLatch? fallbackLatch;
  final ShadowMonitors? shadowMonitors;
  final ValueChanged<MonitorEngineDiagnostics>? onDiagnostics;
  final EngineRecovery? engineRecovery;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> with WidgetsBindingObserver {
  static const _thumbnailDelay = Duration(milliseconds: 600);
  final Set<String> _snapshotAttempts = {};
  late final bool _deferThumbnails;
  late final bool _adaptiveConfigured;
  late final EngineRecovery? _recovery;
  bool _adaptiveDeferThumbnails = false;
  final Map<String, (RtspSession, VoidCallback)> _thumbnailWatchers = {};
  final Map<String, RtspSession> _readyThumbnails = {};
  final Set<String> _capturedThumbnails = {};
  Timer? _thumbnailTimer;
  int _thumbnailGeneration = 0;
  bool _capturingThumbnail = false;
  late final SessionMetrics _metrics;
  late final MonitorController _controller;
  final _toolbarFocus = FocusNode(
    debugLabel: 'Monitor toolbar',
    skipTraversal: true,
  );
  Timer? _controlsTimer;
  Timer? _diagnosticTimer;
  final ValueNotifier<int> _diagnosticTick = ValueNotifier(0);
  int _page = 0;
  Set<int>? _viewportSlots;
  bool? _mainStreams;
  final ValueNotifier<bool> _controlsVisible = ValueNotifier(false);
  late DateTime _lastInteraction;
  bool get _showControls => _controlsVisible.value;
  bool _showDiagnostics = false;
  String? _focusedCameraId;
  bool _restoreMonitorPage = true;
  String? _lastLayoutId;
  bool _appActive = true;
  bool _refreshingDiagnostics = false;
  bool _inDependencies = false;
  Object? _feedToken;

  @override
  void initState() {
    super.initState();
    _metrics = widget.metricsFactory();
    final customFactory = !identical(widget.sessionFactory, RtspSession.new);
    final flags =
        widget.engineFlags ??
        (customFactory
            ? EngineFlags(
                texture: EngineFlags.current.texture,
                windowsQueue: EngineFlags.current.windowsQueue,
                engine: EngineMode.legacy,
                adaptive: EngineFlags.current.adaptive,
                openCap: EngineFlags.current.openCap,
                deferThumbnails: EngineFlags.current.deferThumbnails,
              )
            : null);
    final recovery =
        widget.engineRecovery ??
        (widget.engineFlags == null ? EngineRecovery.instance : null);
    _recovery = recovery;
    final adaptiveOverride = recovery?.adaptiveOverride.value;
    final baseFlags = flags ?? EngineFlags.current;
    final effectiveFlags =
        adaptiveOverride != null &&
            !(recovery?.appliedAtLaunch ?? false) &&
            baseFlags.engine == EngineMode.rust
        ? baseFlags.copyWith(adaptive: adaptiveOverride)
        : baseFlags;
    _deferThumbnails = effectiveFlags.deferThumbnails;
    _adaptiveConfigured = effectiveFlags.adaptive;
    _controller = MonitorController(
      flags: effectiveFlags,
      bridgeFactory: widget.bridgeFactory,
      clock: widget.engineClock,
      fallbackLatch: widget.fallbackLatch,
      playerFactory: widget.playerFactory,
      shadowMonitors: widget.shadowMonitors,
      legacySessionBuilder: customFactory
          ? ({
              required camera,
              required password,
              required defaultPort,
              required bufferMs,
              required useMainStream,
              required connectionCoordinator,
              required connectionPriority,
              shadowMonitors,
              shadowLayout,
            }) => widget.sessionFactory(
              camera: camera,
              password: password,
              defaultPort: defaultPort,
              bufferMs: bufferMs,
              useMainStream: useMainStream,
              connectionCoordinator: connectionCoordinator,
              connectionPriority: connectionPriority,
            )
          : null,
      metricsTrackFactory: _metrics.track,
      onSessionsChanged: _onSessionsChanged,
      onDiagnosticsChanged: widget.onDiagnostics,
    );
    _feedToken = EngineDiagnosticsFeed.instance.attach(
      peek: _metricsSample,
      refresh: _controller.refreshDiagnostics,
    );
    _controller.diagnostics.addListener(_onControllerDiagnostics);
    WidgetsBinding.instance.addObserver(this);
    _lastInteraction = widget.now();
    _controlsVisible.addListener(_syncSystemUiMode);
    _syncSystemUiMode();
  }

  MonitorMetricsSample _metricsSample() {
    final sessions = _controller.sessions.values.toList();
    final diagnostics = _controller.diagnostics.value;
    final adaptation = diagnostics.effectiveMode == EngineMode.rust
        ? EngineAdaptiveLabels.summary(
            diagnostics,
            configured: _adaptiveConfigured,
          )
        : null;
    return MonitorMetricsSample.aggregate(
      engine: diagnostics,
      hardwareDecoders: [for (final item in sessions) item.hardwareDecoder],
      nominalFps: [for (final item in sessions) item.currentFramesPerSecond],
      droppedFrames: [for (final item in sessions) item.droppedFrames],
      sessions: sessions.length,
      reconnecting: sessions
          .where(
            (item) => item.status.value == CameraPlaybackStatus.reconnecting,
          )
          .length,
      openingConnections: _controller.openingConnections,
      queuedOpens: _controller.queuedOpens,
      renderer: !kIsWeb && RtspLiveTuning.softwareVideo(Platform.environment)
          ? 'software'
          : null,
      adaptation: adaptation,
    );
  }

  void _onControllerDiagnostics() {
    if (!mounted) return;
    final defers = _controller.diagnostics.value.defersThumbnails;
    if (defers != _adaptiveDeferThumbnails) {
      _adaptiveDeferThumbnails = defers;
      if (defers) {
        _cancelThumbnails();
      } else {
        _bindPendingSnapshots();
      }
    }
    if (!_inDependencies) setState(() {});
  }

  void _onSessionsChanged() {
    if (!mounted) return;
    _bindPendingSnapshots();
    if (!_inDependencies) setState(() {});
  }

  void _bindPendingSnapshots() {
    if (!mounted) return;
    final store = AppScope.of(context);
    final cameraById = {for (final camera in store.cameras) camera.id: camera};
    if (_deferThumbnails) {
      _watchThumbnails(cameraById);
      return;
    }
    for (final entry in _controller.sessions.entries) {
      final camera = cameraById[entry.key];
      if (camera != null) _captureFirstSnapshot(camera, entry.value);
    }
  }

  void _syncSystemUiMode() {
    if (kIsWeb) return;
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          _controlsVisible.value
              ? SystemUiMode.edgeToEdge
              : SystemUiMode.immersiveSticky,
        ),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!_appActive) {
        _appActive = true;
        _syncDiagnosticRefresh();
        _syncSystemUiMode();
        unawaited(_syncSessions());
      }
      return;
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      if (!_appActive) return;
      _appActive = false;
      _diagnosticTimer?.cancel();
      _controlsTimer?.cancel();
      _controller.setLifecycleActive(false);
      _cancelThumbnails();
      if (mounted) setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inDependencies = true;
    try {
      unawaited(_syncSessions());
    } finally {
      _inDependencies = false;
    }
  }

  @override
  void dispose() {
    if (_feedToken case final token?) {
      EngineDiagnosticsFeed.instance.detach(token);
    }
    WidgetsBinding.instance.removeObserver(this);
    _controlsTimer?.cancel();
    _diagnosticTimer?.cancel();
    _controlsVisible.removeListener(_syncSystemUiMode);
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    _cancelThumbnails();
    for (final id in _thumbnailWatchers.keys.toList()) {
      _unwatchThumbnail(id);
    }
    _readyThumbnails.clear();
    _diagnosticTick.dispose();
    _controlsVisible.dispose();
    _toolbarFocus.dispose();
    _controller.diagnostics.removeListener(_onControllerDiagnostics);
    unawaited(_controller.dispose());
    _metrics.dispose();
    super.dispose();
  }

  Future<void> _syncSessions() async {
    if (!mounted) return;
    final store = AppScope.of(context);
    final television = DeviceEnvironmentScope.of(context).isTelevision;
    final ids = store.config.slotCameraIds;
    final cameraById = {for (final camera in store.cameras) camera.id: camera};
    if (_restoreMonitorPage) {
      _page = store.config.lastMonitorPage;
      _restoreMonitorPage = false;
    } else if (_lastLayoutId != null &&
        _lastLayoutId != store.config.layoutId) {
      _page = 0;
      _viewportSlots = null;
      unawaited(store.updateSettings(lastMonitorPage: 0));
    }
    _lastLayoutId = store.config.layoutId;
    final pageSize = _pageSize(
      store.activeLayout,
      MediaQuery.sizeOf(context).width,
    );
    final pages = max(1, (ids.length + pageSize - 1) ~/ pageSize);
    _page = _page.clamp(0, pages - 1);
    if (_focusedCameraId != null && !ids.contains(_focusedCameraId)) {
      _focusedCameraId = null;
    }
    final start = _page * pageSize;
    final end = (start + pageSize).clamp(0, ids.length);
    final pageSlots = ids.sublist(start, end);
    if (_focusedCameraId != null && !pageSlots.contains(_focusedCameraId)) {
      _focusedCameraId = null;
    }
    if (!_appActive && !_controller.isRustActive) return;

    final slots = <MonitorSlotIntent>[];
    for (var index = start; index < end; index++) {
      final id = ids[index];
      if (id == null) continue;
      final camera = cameraById[id];
      if (camera == null) continue;
      final effectiveCamera = store.resolveCamera(camera);
      final visible =
          !store.config.simpleMode ||
          _viewportSlots == null ||
          _viewportSlots!.contains(index);
      slots.add(
        MonitorSlotIntent(
          camera: effectiveCamera,
          rawCamera: camera,
          visible: visible,
          hasSubStream: effectiveCamera.activeChannel?.sub != null,
          revisionOverride: store.credentialRevisionFor(camera.id),
        ),
      );
    }

    final intent = MonitorLayoutIntent(
      slots: slots,
      focusedCameraId: _focusedCameraId,
      simpleMode: store.config.simpleMode,
      resourceMode: store.config.resourceMode,
      defaultStreamMode: store.config.defaultStreamMode,
      manualMainStream: _mainStreams,
      bufferMs: store.config.bufferMs,
      defaultPort: store.config.defaultPort,
      television: television,
      desktop: _desktop,
      liveTuning: _desktop || television,
      active: _appActive,
      resolveOpen: _resolveOpen,
    );
    await _controller.syncLayout(intent);
    if (mounted) _bindPendingSnapshots();
  }

  Future<ResolvedCameraOpen> _resolveOpen(String cameraId) async {
    if (!mounted) {
      return const ResolvedCameraFailed(EngineEffectOutcome.rejected);
    }
    final currentStore = AppScope.of(context);
    final raw = currentStore.cameras
        .where((item) => item.id == cameraId)
        .firstOrNull;
    if (raw == null) {
      return const ResolvedCameraFailed(EngineEffectOutcome.missingConfig);
    }
    final secret = await currentStore.passwordFor(raw);
    if (!mounted) {
      return const ResolvedCameraFailed(EngineEffectOutcome.rejected);
    }
    final latestStore = AppScope.of(context);
    final latestRaw = latestStore.cameras
        .where((item) => item.id == cameraId)
        .firstOrNull;
    if (latestRaw == null) {
      return const ResolvedCameraFailed(EngineEffectOutcome.missingConfig);
    }
    return ResolvedCameraReady(
      camera: latestStore.resolveCamera(latestRaw),
      password: secret,
      defaultPort: latestStore.config.defaultPort,
    );
  }

  void _captureFirstSnapshot(CameraDevice camera, RtspSession session) {
    if (_adaptiveDeferThumbnails ||
        camera.thumbnailCapturedAt != null ||
        !_snapshotAttempts.add(camera.id)) {
      return;
    }
    late final VoidCallback listener;
    listener = () {
      if (!session.firstFrameRendered.value) return;
      session.firstFrameRendered.removeListener(listener);
      if (_adaptiveDeferThumbnails) {
        _snapshotAttempts.remove(camera.id);
        return;
      }
      unawaited(_saveSnapshot(camera.id, session));
    };
    session.firstFrameRendered.addListener(listener);
    if (session.firstFrameRendered.value) listener();
  }

  Future<void> _saveSnapshot(String cameraId, RtspSession session) async {
    final store = AppScope.of(context);
    try {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!mounted ||
          _adaptiveDeferThumbnails ||
          _controller.sessionFor(cameraId) != session) {
        _snapshotAttempts.remove(cameraId);
        return;
      }
      final bytes = await session.screenshot().timeout(
        const Duration(seconds: 3),
      );
      if (bytes == null || !mounted) {
        _snapshotAttempts.remove(cameraId);
        return;
      }
      final capturedAt = DateTime.now().toUtc();
      final png = await _thumbnailPng(bytes);
      if (png == null) return;
      await store.updateCameraSnapshot(cameraId, png, capturedAt: capturedAt);
    } on Object {
      _snapshotAttempts.remove(cameraId);
    }
  }

  Future<Uint8List?> _thumbnailPng(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 640,
      allowUpscaling: false,
    );
    try {
      final frame = await codec.getNextFrame();
      try {
        final data = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        return data?.buffer.asUint8List();
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  bool _wantsThumbnail(String id, CameraDevice? camera) =>
      camera != null &&
      camera.thumbnailCapturedAt == null &&
      !_capturedThumbnails.contains(id);

  void _watchThumbnails(Map<String, CameraDevice> cameraById) {
    final sessions = _controller.sessions;
    for (final entry in _thumbnailWatchers.entries.toList()) {
      if (!identical(sessions[entry.key], entry.value.$1) ||
          !_wantsThumbnail(entry.key, cameraById[entry.key])) {
        _unwatchThumbnail(entry.key);
      }
    }
    _readyThumbnails.removeWhere(
      (id, session) => !identical(sessions[id], session),
    );
    for (final entry in sessions.entries) {
      final id = entry.key;
      if (!_wantsThumbnail(id, cameraById[id]) ||
          _thumbnailWatchers.containsKey(id)) {
        continue;
      }
      final session = entry.value;
      void listener() {
        if (session.firstFrameRendered.value) _queueThumbnail(id, session);
      }

      session.firstFrameRendered.addListener(listener);
      _thumbnailWatchers[id] = (session, listener);
      if (session.firstFrameRendered.value) _readyThumbnails[id] = session;
    }
    _settleThumbnails();
  }

  void _unwatchThumbnail(String id) {
    final watcher = _thumbnailWatchers.remove(id);
    if (watcher == null) return;
    watcher.$1.firstFrameRendered.removeListener(watcher.$2);
  }

  void _queueThumbnail(String id, RtspSession session) {
    if (!mounted || !identical(_controller.sessionFor(id), session)) return;
    _readyThumbnails[id] = session;
    _settleThumbnails();
  }

  void _settleThumbnails() {
    _cancelThumbnails();
    if (!mounted ||
        !_appActive ||
        _adaptiveDeferThumbnails ||
        _readyThumbnails.isEmpty) {
      return;
    }
    _thumbnailTimer = Timer(_thumbnailDelay, _captureNextThumbnail);
  }

  void _cancelThumbnails() {
    _thumbnailGeneration++;
    _thumbnailTimer?.cancel();
    _thumbnailTimer = null;
  }

  bool _thumbnailCurrent(String id, RtspSession session, int generation) =>
      mounted &&
      _appActive &&
      !_adaptiveDeferThumbnails &&
      generation == _thumbnailGeneration &&
      identical(_controller.sessionFor(id), session) &&
      session.firstFrameRendered.value;

  void _captureNextThumbnail() {
    _thumbnailTimer = null;
    if (!mounted ||
        _capturingThumbnail ||
        !_appActive ||
        _adaptiveDeferThumbnails) {
      return;
    }
    _readyThumbnails.removeWhere(
      (id, session) =>
          !identical(_controller.sessionFor(id), session) ||
          !session.firstFrameRendered.value,
    );
    if (_readyThumbnails.isEmpty) return;
    final id = _readyThumbnails.keys.first;
    final session = _readyThumbnails.remove(id)!;
    _capturingThumbnail = true;
    unawaited(
      _captureThumbnail(id, session, _thumbnailGeneration).whenComplete(() {
        _capturingThumbnail = false;
        if (mounted && _readyThumbnails.isNotEmpty) _settleThumbnails();
      }),
    );
  }

  Future<void> _captureThumbnail(
    String id,
    RtspSession session,
    int generation,
  ) async {
    final store = AppScope.of(context);
    final owner = session.generation;
    final ownsPlayer = session.player != null;
    bool stale() {
      if (session.generation == owner &&
          _thumbnailCurrent(id, session, generation)) {
        return false;
      }
      if (mounted && identical(_controller.sessionFor(id), session)) {
        _readyThumbnails[id] = session;
      }
      return true;
    }

    try {
      final shot = session.screenshot();
      final Uint8List? bytes;
      try {
        bytes = await shot.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        final ended = shot.then<void>((_) {}, onError: (_) {});
        await (ownsPlayer ? ended : Future.any([ended, session.whenDisposed]));
        return;
      }
      if (stale() || bytes == null) return;
      final capturedAt = DateTime.now().toUtc();
      final png = await _thumbnailPng(bytes);
      if (png == null || stale()) return;
      _capturedThumbnails.add(id);
      _unwatchThumbnail(id);
      if (!await store.updateCameraSnapshot(id, png, capturedAt: capturedAt)) {
        _capturedThumbnails.remove(id);
      }
    } on Object {
      return;
    }
  }

  Future<void> _toggleWindowFullscreen() async {
    try {
      final fullscreen = await windowManager.isFullScreen();
      await windowManager.setFullScreen(!fullscreen);
    } on Object {
      return;
    }
  }

  void _changePage(int page, AppStore store) {
    setState(() {
      _page = page;
      _viewportSlots = null;
      _focusedCameraId = null;
    });
    unawaited(store.updateSettings(lastMonitorPage: page));
    unawaited(_syncSessions());
  }

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    final layout = store.activeLayout;
    final slots = store.config.slotCameraIds;
    final perPage = _pageSize(layout, MediaQuery.sizeOf(context).width);
    final pages = max(1, (slots.length + perPage - 1) ~/ perPage);
    if (_page >= pages) _page = pages - 1;
    final focusedIndex = _focusedCameraId == null
        ? -1
        : slots.indexOf(_focusedCameraId!);
    final from = _page * perPage;
    final visibleCount = (slots.length - from).clamp(0, perPage);
    final cameraById = {for (final camera in store.cameras) camera.id: camera};
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _handleBack();
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent) {
            if (!_showControls &&
                {
                  LogicalKeyboardKey.arrowUp,
                  LogicalKeyboardKey.arrowDown,
                  LogicalKeyboardKey.arrowLeft,
                  LogicalKeyboardKey.arrowRight,
                  LogicalKeyboardKey.select,
                  LogicalKeyboardKey.enter,
                  LogicalKeyboardKey.gameButtonA,
                }.contains(event.logicalKey)) {
              _revealControls();
              return KeyEventResult.handled;
            }
            _revealControls();
            if (event.logicalKey == LogicalKeyboardKey.escape) {
              _handleBack();
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.f3) {
              setState(() => _showDiagnostics = !_showDiagnostics);
              _syncDiagnosticRefresh();
              if (!_showDiagnostics) _scheduleControlsHide();
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.f2) {
              widget.onConfigure();
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.pageUp ||
                event.logicalKey == LogicalKeyboardKey.pageDown) {
              final pageSize = _pageSize(
                AppScope.of(context).activeLayout,
                MediaQuery.sizeOf(context).width,
              );
              final pageCount = max(
                1,
                (AppScope.of(context).config.slotCameraIds.length +
                        pageSize -
                        1) ~/
                    pageSize,
              );
              final delta = event.logicalKey == LogicalKeyboardKey.pageUp
                  ? -1
                  : 1;
              final next = (_page + delta).clamp(0, pageCount - 1);
              if (next != _page) {
                _changePage(next, AppScope.of(context));
              }
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.f11) {
              unawaited(_toggleWindowFullscreen());
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.f4) {
              final layouts = LayoutPreset.all;
              final current = layouts.indexWhere(
                (item) => item.id == layout.id,
              );
              unawaited(
                AppScope.of(context)
                    .setLayout(layouts[(current + 1) % layouts.length].id),
              );
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: ValueListenableBuilder<bool>(
          valueListenable: _controlsVisible,
          builder: (context, visible, child) => MouseRegion(
            cursor: visible
                ? SystemMouseCursors.basic
                : SystemMouseCursors.none,
            onHover: (event) {
              if (event.delta != Offset.zero) _revealControls();
            },
            child: Listener(
              onPointerDown: (_) => _revealControls(),
              child: child,
            ),
          ),
          child: Scaffold(
            backgroundColor: const Color(0xFF06090F),
            body: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: RepaintBoundary(
                    key: const ValueKey('monitorViewport'),
                    child: store.cameras.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const MonitorEmptyView(
                                  message: 'Adicione sua primeira câmera para ver a imagem aqui.',
                                ),
                                FilledButton.icon(
                                  onPressed: widget.onConfigure,
                                  icon: const Icon(Icons.add),
                                  label: const Text('Adicionar câmera'),
                                ),
                              ],
                            ),
                          )
                        : visibleCount == 0
                        ? const MonitorEmptyView(
                            message: 'A grade está vazia. Associe câmeras em Layouts.',
                          )
                        : MonitorCameraViewport(
                            layout: layout,
                            onVisibleSlotsChanged: store.config.simpleMode
                                ? (slots) {
                                    if (setEquals(_viewportSlots, slots)) {
                                      return;
                                    }
                                    _viewportSlots = slots;
                                    unawaited(_syncSessions());
                                  }
                                : null,
                            pageStart: from,
                            freeformSlots: store.config.freeformSlots,
                            focusedIndex:
                                focusedIndex >= from &&
                                    focusedIndex < from + visibleCount
                                ? focusedIndex - from
                                : null,
                            children: _cameraTiles(
                              slots,
                              from,
                              visibleCount,
                              cameraById,
                            ),
                          ),
                  ),
                ),

                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _controlsVisible,
                    builder: (context, visible, _) => visible
                        ? SafeArea(
                            bottom: false,
                            child: Focus(
                              focusNode: _toolbarFocus,
                              child: _toolbar(context, store, layout, pages),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
                if (_showDiagnostics && !store.config.simpleMode)
                  Positioned(
                    top: 76,
                    right: 12,
                    child: ListenableBuilder(
                      listenable: _diagnosticTick,
                      builder: (context, _) =>
                          _diagnostics(context, store, slots),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _cameraTiles(
    List<String?> slots,
    int from,
    int visibleCount,
    Map<String, CameraDevice> cameraById,
  ) {
    final tiles = <Widget>[];
    var controllerSlot = 0;
    for (var offset = 0; offset < visibleCount; offset++) {
      final slotIndex = from + offset;
      final id = slots[slotIndex];
      final camera = id == null ? null : cameraById[id];
      final wireSlot = camera == null ? null : controllerSlot++;
      tiles.add(_cameraTile(slots, slotIndex, cameraById, wireSlot: wireSlot));
    }
    return tiles;
  }

  Widget _cameraTile(
    List<String?> slots,
    int slotIndex,
    Map<String, CameraDevice> cameraById, {
    int? wireSlot,
  }) {
    final store = AppScope.of(context);
    final id = slots[slotIndex];
    final camera = id == null ? null : cameraById[id];
    final session = id == null ? null : _controller.sessionFor(id);
    return MonitorCameraTile(
      key: ValueKey('monitor-camera-slot-$slotIndex'),
      camera: camera,
      simpleMode: store.config.simpleMode,
      fitMode: store.config.videoFitMode,
      labelMode: store.config.monitorLabelMode,
      showMenu: false,
      slotIndex: wireSlot,
      onRenderBoxChanged: wireSlot == null
          ? null
          : (size) => _controller.resizeSlot(wireSlot, size),
      autofocus:
          DeviceEnvironmentScope.of(context).isTelevision &&
          camera != null &&
          (slotIndex ==
                  _page *
                      _pageSize(
                        store.activeLayout,
                        MediaQuery.sizeOf(context).width,
                      ) ||
              _focusedCameraId == id),
      session: session,
      onChoose: () => _chooseCamera(slotIndex),
      onDoubleTap: store.config.simpleMode
          ? () => _toggleCameraFocus(camera)
          : null,
      onTap: () {
        if (store.config.simpleMode && _focusedCameraId == null) {
          _chooseCamera(slotIndex);
          return;
        }
        if (camera != null) {
          setState(() {
            _focusedCameraId = _focusedCameraId == camera.id ? null : camera.id;
          });
          _syncBackgroundSessions();
          if (store.config.simpleMode) unawaited(_syncSessions());
        } else {
          _chooseCamera(slotIndex);
        }
      },
      onFocus: camera == null
          ? null
          : () {
              setState(() {
                _focusedCameraId = _focusedCameraId == camera.id
                    ? null
                    : camera.id;
              });
              _syncBackgroundSessions();
            },
      onRetry: session == null ? null : () => session.start(),
    );
  }

  void _toggleCameraFocus(CameraDevice? camera) {
    if (camera == null) return;
    setState(
      () => _focusedCameraId = _focusedCameraId == camera.id ? null : camera.id,
    );
    _syncBackgroundSessions();
    if (AppScope.of(context).config.simpleMode) unawaited(_syncSessions());
    _revealControls();
  }

  Future<void> _chooseCamera(int index) async {
    final store = AppScope.of(context);
    _revealControls();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => CameraPicker(
        store: store,
        position: index + 1,
        selectedId: store.config.slotCameraIds[index],
        onSelected: (id) {
          Navigator.pop(context);
          unawaited(store.setSlot(index, id));
        },
      ),
    );
    if (mounted) _revealControls();
  }

  Widget _diagnostics(
    BuildContext context,
    AppStore store,
    List<String?> slots,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    return SizedBox(
      width: width < 380 ? width - 24 : 340,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.65,
        ),
        child: Material(
          color: const Color(0xF0121924),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Diagnósticos da sessão',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: 'Fechar diagnósticos',
                        onPressed: _closeDiagnostics,
                        icon: const Icon(Icons.close, color: Colors.white70),
                      ),
                    ],
                  ),
                  Text(
                    '${store.activeLayout.name} · cache ${store.config.bufferMs} · ${store.config.resourceMode}',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  if (_controller.isRustActive &&
                      (_adaptiveConfigured || _recovery != null))
                    _diagnosticAdaptive(),
                  const Divider(color: Color(0xFF344153)),
                  for (var index = 0; index < slots.length; index++)
                    if (slots[index] case final String id)
                      _diagnosticCamera(store, id, index),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _diagnosticAdaptive() =>
      ValueListenableBuilder<MonitorEngineDiagnostics>(
        valueListenable: _controller.diagnostics,
        builder: (context, diag, _) {
          final details = EngineAdaptiveLabels.summary(
            diag,
            configured: _adaptiveConfigured,
          );
          return Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Adaptação · $details',
                    key: const ValueKey('monitor-adaptive-status'),
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ),
                TextButton(
                  key: const ValueKey('monitor-adaptive-toggle'),
                  onPressed: () => _setAdaptiveEnabled(!diag.adaptiveEnabled),
                  child: Text(diag.adaptiveEnabled ? 'Desligar' : 'Ativar'),
                ),
              ],
            ),
          );
        },
      );

  Widget _diagnosticCamera(AppStore store, String id, int index) {
    final camera = store.cameras.where((item) => item.id == id).firstOrNull;
    final session = _controller.sessionFor(id);
    if (camera == null) return const SizedBox.shrink();
    if (session == null) {
      return _diagnosticRow(
        index,
        camera.name,
        'Em espera',
        'Aguardando a abertura desta câmera.',
      );
    }
    return ValueListenableBuilder<CameraPlaybackStatus>(
      valueListenable: session.status,
      builder: (context, status, _) => _diagnosticRow(
        index,
        camera.name,
        switch (status) {
          CameraPlaybackStatus.idle => 'Aguardando',
          CameraPlaybackStatus.connecting => 'Conectando',
          CameraPlaybackStatus.playing => 'Ao vivo',
          CameraPlaybackStatus.reconnecting => 'Reconectando',
          CameraPlaybackStatus.error => 'Falha',
          CameraPlaybackStatus.paused => 'Pausada',
        },
        [
          if (session.currentResolution != null) session.currentResolution!,
          if (session.currentFramesPerSecond != null)
            '${session.currentFramesPerSecond!.toStringAsFixed(1)} fps nominal',
          if (session.currentBitrate != null)
            '${(session.currentBitrate! / 1000000).toStringAsFixed(1)} Mbps',
          if (session.hardwareDecoder case final decoder?
              when decoder.isNotEmpty)
            decoder == 'no' ? 'Decodificação por CPU' : 'Decodificação por GPU',
          if (session.droppedFrames case final dropped? when dropped > 0)
            '$dropped quadros perdidos',
          if (session.firstFrameLatencyMs != null)
            'Primeiro quadro ${session.firstFrameLatencyMs} ms',
          if (session.reconnectAttempts > 0)
            '${session.reconnectAttempts} tentativas de reconexão',
          if (session.nextRetryDelay case final delay?)
            'Nova tentativa em ${delay.inSeconds} s',
          if (session.error.value case final error? when error.isNotEmpty)
            error,
        ].join(' · '),
      ),
    );
  }

  Widget _diagnosticRow(int index, String name, String state, String details) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 28,
              child: Text(
                '${index + 1}',
                style: const TextStyle(color: Colors.white54),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: const TextStyle(color: Colors.white)),
                  if (details.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        details,
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 11,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              state,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ],
        ),
      );

  void _setAdaptiveEnabled(bool enabled) {
    _controller.setAdaptiveEnabled(enabled);
    final recovery = _recovery;
    if (recovery != null) {
      unawaited(recovery.requestAdaptive(enabled));
    }
  }

  void _syncBackgroundSessions() {
    _controller.updateFocus(_focusedCameraId);
  }

  void _handleBack() {
    if (_focusedCameraId != null) {
      setState(() => _focusedCameraId = null);
      _syncBackgroundSessions();
      if (AppScope.of(context).config.simpleMode) unawaited(_syncSessions());
    } else if (_showDiagnostics) {
      _closeDiagnostics();
    } else if (!_showControls) {
      _revealControls();
    } else {
      widget.onExit();
    }
  }

  void _scheduleControlsHide() {
    _lastInteraction = widget.now();
    if (_controlsTimer?.isActive ?? false) return;
    _controlsTimer = Timer(const Duration(seconds: 4), _hideControlsWhenIdle);
  }

  void _hideControlsWhenIdle() {
    if (!mounted || !_appActive || _showDiagnostics) return;
    if (ModalRoute.of(context)?.isCurrent == false || _toolbarFocus.hasFocus) {
      _scheduleControlsHide();
      return;
    }
    final remaining =
        const Duration(seconds: 4) - widget.now().difference(_lastInteraction);
    if (remaining > Duration.zero) {
      _controlsTimer = Timer(remaining, _hideControlsWhenIdle);
    } else {
      _controlsVisible.value = false;
    }
  }

  void _revealControls() {
    if (!_appActive) return;
    _controlsVisible.value = true;
    _scheduleControlsHide();
  }

  void _closeDiagnostics() {
    setState(() => _showDiagnostics = false);
    _syncDiagnosticRefresh();
    _scheduleControlsHide();
  }

  void _syncDiagnosticRefresh() {
    _diagnosticTimer?.cancel();
    if (_showDiagnostics && _appActive) {
      unawaited(_refreshDiagnosticMetrics());
      _diagnosticTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(_refreshDiagnosticMetrics());
      });
    }
  }

  Future<void> _refreshDiagnosticMetrics() async {
    if (_refreshingDiagnostics || !_appActive || !mounted) return;
    _refreshingDiagnostics = true;
    try {
      await _controller.refreshDiagnostics();
      if (mounted && _appActive && _showDiagnostics) {
        _diagnosticTick.value++;
      }
    } finally {
      _refreshingDiagnostics = false;
    }
  }

  Widget _toolbar(
    BuildContext context,
    AppStore store,
    LayoutPreset layout,
    int pages,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 600;
    final veryCompact = width < 380;
    final mainStreams = StreamSelectionPolicy.useMainStream(
      resourceMode: store.config.resourceMode,
      defaultStreamMode: store.config.defaultStreamMode,
      manualChoice: _mainStreams,
    );
    final desktop =
        !kIsWeb &&
        {
          TargetPlatform.windows,
          TargetPlatform.linux,
          TargetPlatform.macOS,
        }.contains(defaultTargetPlatform);
    return Material(
      color: const Color(0xFF101C2E),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: veryCompact ? 4 : 12,
          vertical: veryCompact ? 3 : 6,
        ),
        child: Row(
          children: [
            IconButton(
              visualDensity: veryCompact ? VisualDensity.compact : null,
              tooltip: store.config.simpleMode
                  ? 'Ajustes'
                  : 'Voltar para início',
              onPressed: widget.onExit,
              icon: const Icon(Icons.arrow_back, color: Colors.white),
            ),
            IconButton(
              visualDensity: veryCompact ? VisualDensity.compact : null,
              tooltip: _focusedCameraId == null
                  ? 'Ampliar câmera selecionada'
                  : 'Voltar à grade',
              onPressed: () {
                setState(() {
                  if (_focusedCameraId == null) {
                    final selectedIndex =
                        _page *
                        _pageSize(
                          store.activeLayout,
                          MediaQuery.sizeOf(context).width,
                        );
                    _focusedCameraId = store.config.slotCameraIds
                        .skip(selectedIndex)
                        .take(
                          _pageSize(
                            store.activeLayout,
                            MediaQuery.sizeOf(context).width,
                          ),
                        )
                        .whereType<String>()
                        .firstOrNull;
                  } else {
                    _focusedCameraId = null;
                  }
                });
                _syncBackgroundSessions();
                if (store.config.simpleMode) unawaited(_syncSessions());
              },
              icon: Icon(
                _focusedCameraId == null
                    ? Icons.fullscreen
                    : Icons.fullscreen_exit,
                color: Colors.white,
              ),
            ),
            SizedBox(width: veryCompact ? 2 : 4),
            Expanded(
              child: Text(
                veryCompact
                    ? 'MONITOR'
                    : 'MONITOR  ·  ${store.cameras.length} CÂMERAS',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: veryCompact ? 11 : (compact ? 12 : 14),
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                ),
              ),
            ),
            if (pages > 1 && _focusedCameraId == null && !compact)
              IconButton(
                tooltip: 'Página anterior',
                onPressed: _page > 0
                    ? () => _changePage(_page - 1, store)
                    : null,
                icon: Icon(
                  Icons.chevron_left,
                  color: _page > 0 ? Colors.white : Colors.white38,
                ),
              ),
            if (pages > 1 && _focusedCameraId == null && !compact)
              Text(
                '${_page + 1}/$pages',
                style: const TextStyle(color: Colors.white),
              ),
            if (pages > 1 && _focusedCameraId == null && !compact)
              IconButton(
                tooltip: 'Próxima página',
                onPressed: _page + 1 < pages
                    ? () => _changePage(_page + 1, store)
                    : null,
                icon: Icon(
                  Icons.chevron_right,
                  color: _page + 1 < pages ? Colors.white : Colors.white38,
                ),
              ),
            if (!store.config.simpleMode)
              Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF1E293B),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFF334155)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: 'Alta Definição (HD - Fluxo principal)',
                      child: InkWell(
                        key: const ValueKey('monitor-stream-hd'),
                        borderRadius: const BorderRadius.horizontal(
                          left: Radius.circular(7),
                        ),
                        onTap: () {
                          if (_mainStreams != true) {
                            setState(() => _mainStreams = true);
                            unawaited(_restartSessions());
                          }
                        },
                        child: Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: veryCompact ? 6 : 9,
                            vertical: veryCompact ? 4 : 5,
                          ),
                          decoration: BoxDecoration(
                            color: mainStreams
                                ? const Color(0xFF2563EB)
                                : Colors.transparent,
                            borderRadius: const BorderRadius.horizontal(
                              left: Radius.circular(7),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.hd,
                                size: 16,
                                color: mainStreams
                                    ? Colors.white
                                    : const Color(0xFF94A3B8),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                'HD',
                                style: TextStyle(
                                  color: mainStreams
                                      ? Colors.white
                                      : const Color(0xFF94A3B8),
                                  fontSize: 12,
                                  fontWeight: mainStreams
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Tooltip(
                      message: 'Econômico (SD - Subfluxo)',
                      child: InkWell(
                        key: const ValueKey('monitor-stream-sd'),
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(7),
                        ),
                        onTap: () {
                          if (_mainStreams != false) {
                            setState(() => _mainStreams = false);
                            unawaited(_restartSessions());
                          }
                        },
                        child: Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: veryCompact ? 6 : 9,
                            vertical: veryCompact ? 4 : 5,
                          ),
                          decoration: BoxDecoration(
                            color: !mainStreams
                                ? const Color(0xFF0D9488)
                                : Colors.transparent,
                            borderRadius: const BorderRadius.horizontal(
                              right: Radius.circular(7),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.sd,
                                size: 16,
                                color: !mainStreams
                                    ? Colors.white
                                    : const Color(0xFF94A3B8),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                'SD',
                                style: TextStyle(
                                  color: !mainStreams
                                      ? Colors.white
                                      : const Color(0xFF94A3B8),
                                  fontSize: 12,
                                  fontWeight: !mainStreams
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            SizedBox(width: veryCompact ? 2 : 6),
            PopupMenuButton<String>(
              padding: veryCompact
                  ? EdgeInsets.zero
                  : const EdgeInsets.all(8.0),
              tooltip: 'Ações do monitor',
              iconColor: Colors.white,
              onSelected: (value) {
                if (value == 'mode') {
                  store.updateSettings(simpleMode: !store.config.simpleMode);
                } else if (value.startsWith('layout:')) {
                  store.setLayout(value.substring(7));
                } else if (value == 'auto-quality') {
                  setState(() => _mainStreams = null);
                  unawaited(_restartSessions());
                } else if (value == 'cameras') {
                  widget.onConfigure();
                } else if (value == 'layouts') {
                  widget.onOpenLayouts?.call();
                } else if (value == 'previous') {
                  _changePage(_page - 1, store);
                } else if (value == 'next') {
                  _changePage(_page + 1, store);
                } else if (value == 'diagnostics') {
                  setState(() => _showDiagnostics = !_showDiagnostics);
                  _syncDiagnosticRefresh();
                  _revealControls();
                } else if (value == 'adaptive') {
                  _setAdaptiveEnabled(!_controller.adaptiveEnabled);
                } else if (value == 'fullscreen') {
                  unawaited(_toggleWindowFullscreen());
                } else if (value == 'hide') {
                  _controlsVisible.value = false;
                } else if (value == 'shortcuts') {
                  _showKeyboardShortcuts(context);
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'mode',
                  child: Text(
                    store.config.simpleMode ? 'Modo Avançado' : 'Modo Simples',
                  ),
                ),
                if (_mainStreams != null)
                  const PopupMenuItem(
                    value: 'auto-quality',
                    child: Text('Usar qualidade automática'),
                  ),
                const PopupMenuItem(
                  value: 'cameras',
                  child: Text('Configurar câmeras'),
                ),
                if (widget.onOpenLayouts != null)
                  const PopupMenuItem(
                    value: 'layouts',
                    child: Text('Editar layout e perfis'),
                  ),
                if (!store.config.simpleMode)
                  PopupMenuItem(
                    value: 'diagnostics',
                    child: Text(
                      _showDiagnostics
                          ? 'Fechar diagnósticos'
                          : 'Diagnósticos das câmeras',
                    ),
                  ),
                if (_controller.isRustActive &&
                    (_adaptiveConfigured || _recovery != null))
                  PopupMenuItem(
                    value: 'adaptive',
                    child: Text(
                      _controller.adaptiveEnabled
                          ? 'Desligar adaptação automática'
                          : 'Ativar adaptação automática',
                    ),
                  ),
                if (desktop)
                  const PopupMenuItem(
                    value: 'fullscreen',
                    child: Text('Alternar tela cheia'),
                  ),
                if (compact && pages > 1) ...[
                  PopupMenuItem(
                    value: 'previous',
                    enabled: _page > 0,
                    child: const Text('Página anterior'),
                  ),
                  PopupMenuItem(
                    value: 'next',
                    enabled: _page + 1 < pages,
                    child: const Text('Próxima página'),
                  ),
                ],
                const PopupMenuDivider(),
                for (final preset in LayoutPreset.all.where(
                  (preset) =>
                      preset.id == 'FREEFORM' ||
                      preset.id == 'SINGLE' ||
                      preset.id == 'GRID_2H' ||
                      preset.id == 'GRID_4' ||
                      preset.id == 'GRID_9' ||
                      preset.id == 'GRID_16' ||
                      preset.id == 'GRID_ALL',
                ))
                  PopupMenuItem(
                    value: 'layout:${preset.id}',
                    child: Text(preset.name),
                  ),
                const PopupMenuItem(
                  value: 'hide',
                  child: Text('Ocultar controles'),
                ),
                const PopupMenuItem(
                  value: 'shortcuts',
                  child: Text('Teclado e controle remoto'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _restartSessions() async {
    if (!_controller.isRustActive) {
      await _controller.clearLegacySessions();
    }
    if (mounted && _appActive) await _syncSessions();
  }

  Future<void> _showKeyboardShortcuts(BuildContext context) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Atalhos do monitor'),
      content: const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('F11 · alternar tela cheia'),
          Text('F4 · trocar layout'),
          Text('Page Up / Page Down · trocar página'),
          Text('F3 · abrir ou fechar diagnósticos'),
          Text('F2 · configurar câmeras'),
          Text('Esc · voltar à grade ou sair do monitor'),
          SizedBox(height: 12),
          Text('Clique duplo em uma câmera para focá-la.'),
          Text('Setas · navegar entre câmeras e botões'),
          Text('OK / Enter · ampliar a câmera selecionada'),
          Text('Voltar · retornar à grade ou sair do monitor'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Fechar'),
        ),
      ],
    ),
  );

  int _pageSize(LayoutPreset layout, double width) {
    return MonitorPagingPolicy.pageSize(
      cameraCount: layout.cameraCount,
      preference: AppScope.of(context).config.monitorPageSize,
      television: DeviceEnvironmentScope.of(context).isTelevision,
    );
  }
}

bool get _desktop =>
    !kIsWeb &&
    {
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }.contains(defaultTargetPlatform);
