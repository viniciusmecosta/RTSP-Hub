import 'dart:convert';
import 'dart:ui' show FrameTiming, TimingsCallback;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';

const _allowedKeys = {
  'kind',
  't_ms',
  'epoch',
  'session_id',
  'generation',
  'variant',
  'scenario',
  'phase',
  'since_request_ms',
  'preparing',
  'opening',
  'reason',
  'active',
  'input_w',
  'input_h',
  'texture_w',
  'texture_h',
  'texture_basis',
  'decoder',
  'renderer',
  'queue_ms',
  'drops_decode',
  'drops_render',
  'fps_presented',
  'reconnects',
  'texture_id',
  'nominal_fps',
  'frame_interval_us',
  'dropped_frames',
  'total_frames',
  'network_issue',
  'background',
  'c4_state',
  'estimated_vf_fps',
  'render_new_fps',
  'sessions',
  'cpu_pct',
  'gpu_pct',
  'rss_mib',
  'frames',
  'ui_p50_ms',
  'ui_p95_ms',
  'raster_p50_ms',
  'raster_p95_ms',
};

class _Harness {
  _Harness(this.async, {bool enabled = true})
    : metrics = SessionMetrics(
        enabled: enabled,
        clock: () => async.elapsed.inMilliseconds,
        sink: _records.add,
        addTimings: _registered.add,
        removeTimings: _removed.add,
        residentBytes: () => 64 * 1024 * 1024,
      );

  static final _records = <Map<String, Object>>[];
  static final _registered = <TimingsCallback>[];
  static final _removed = <TimingsCallback>[];

  final FakeAsync async;
  final SessionMetrics metrics;

  List<Map<String, Object>> get records => _records;
  List<TimingsCallback> get registered => _registered;
  List<TimingsCallback> get removed => _removed;

  Iterable<Map<String, Object>> kind(String kind) =>
      _records.where((record) => record['kind'] == kind);

  Iterable<Object?> phases() => kind('phase').map((record) => record['phase']);

  static void reset() {
    _records.clear();
    _registered.clear();
    _removed.clear();
  }
}

CameraDevice _syntheticCamera() => CameraDevice(
  id: 'cam-secret-id',
  name: 'Portao Garagem Fundos',
  host: '203.0.113.77',
  port: 8554,
  username: 'operador-sintetico',
  mainPath: '/caminho/privado/main',
  subPath: '/caminho/privado/sub',
);

RtspSession _session(RtspConnectionCoordinator coordinator) => RtspSession(
  camera: _syntheticCamera(),
  password: 'senha-sintetica-123',
  defaultPort: 554,
  bufferMs: 300,
  useMainStream: false,
  connectionCoordinator: coordinator,
);

FrameTiming _frame({required int buildMicros, required int rasterMicros}) =>
    FrameTiming(
      vsyncStart: 0,
      buildStart: 0,
      buildFinish: buildMicros,
      rasterStart: buildMicros,
      rasterFinish: buildMicros + rasterMicros,
      rasterFinishWallTime: buildMicros + rasterMicros,
    );

List<Object> _observeLegacy({required bool enabled}) {
  final observed = <Object>[];
  fakeAsync((async) {
    final harness = _Harness(async, enabled: enabled);
    final coordinator = RtspConnectionCoordinator(
      maxConcurrent: 1,
      spacing: Duration.zero,
      preparationTimeout: const Duration(minutes: 1),
    );
    coordinator.request();
    async.flushMicrotasks();
    final session = _session(coordinator);
    session.attachMetrics(harness.metrics.track());
    void snapshot() => observed.add((
      session.status.value,
      session.error.value,
      session.firstFrameRendered.value,
      session.player == null,
      session.videoController == null,
      session.reconnectAttempts,
      session.nextRetryDelay,
      coordinator.activeConnections,
      coordinator.queuedConnections,
    ));
    session.addListener(snapshot);
    session.status.addListener(snapshot);
    session.start();
    async.flushMicrotasks();
    async.elapse(const Duration(seconds: 3));
    snapshot();
    session.pause();
    async.flushMicrotasks();
    snapshot();
    session.disposeSession();
    async.flushMicrotasks();
    coordinator.dispose();
    harness.metrics.dispose();
    async.flushMicrotasks();
    observed.add(async.pendingTimers.length);
  });
  return observed;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(_Harness.reset);

  test('disabled metrics emit nothing and never start timers', () {
    fakeAsync((async) {
      final harness = _Harness(async, enabled: false);
      final track = harness.metrics.track();
      expect(track, same(SessionMetricsTrack.disabled));
      expect(track.enabled, isFalse);
      track
        ..requested(1)
        ..admitted(1)
        ..opening(1)
        ..ready(1, inputWidth: 1280, inputHeight: 720)
        ..sample(const SessionProbe(generation: 1, active: true, reconnects: 0))
        ..close();
      harness.metrics.sampleProcess();
      async.elapse(const Duration(seconds: 5));
      expect(async.pendingTimers, isEmpty);
      expect(harness.metrics.ticking, isFalse);
      harness.metrics.dispose();
      expect(harness.records, isEmpty);
      expect(harness.registered, isEmpty);
      expect(harness.removed, isEmpty);
    });
  });

  test('enabled metrics stop every timer on dispose', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      expect(async.pendingTimers, isEmpty);
      final first = harness.metrics.track();
      final second = harness.metrics.track();
      expect(harness.metrics.ticking, isTrue);
      expect(async.pendingTimers, hasLength(1));
      first.close();
      expect(harness.metrics.ticking, isTrue);
      second.close();
      expect(async.pendingTimers, isEmpty);
      harness.metrics.track();
      expect(async.pendingTimers, hasLength(1));
      harness.metrics.dispose();
      expect(async.pendingTimers, isEmpty);
      expect(harness.removed, harness.registered);
      final emitted = harness.records.length;
      harness.metrics.sampleProcess();
      expect(harness.records, hasLength(emitted));
    });
  });

  test('session samples are limited to one per interval', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      final track = harness.metrics.track();
      for (var i = 0; i < 5; i++) {
        track.sample(SessionProbe(generation: 1, active: true, reconnects: i));
        async.elapse(const Duration(milliseconds: 200));
      }
      expect(harness.kind('session'), hasLength(1));
      track.sample(
        const SessionProbe(generation: 1, active: true, reconnects: 9),
      );
      expect(harness.kind('session'), hasLength(2));
      expect(harness.kind('session').last['reconnects'], 9);
      harness.metrics
        ..sampleProcess()
        ..sampleProcess();
      expect(harness.kind('process'), hasLength(1));
      harness.metrics.dispose();
    });
  });

  test('drop deltas restart with each generation and counter reset', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      final track = harness.metrics.track();
      void sample(int generation, MetricValue<int> decode, int render) {
        track.sample(
          SessionProbe(
            generation: generation,
            active: true,
            reconnects: 0,
            decodeDrops: decode,
            renderDrops: MetricKnown(render),
          ),
        );
        async.elapse(const Duration(seconds: 1));
      }

      sample(1, const MetricKnown(10), 100);
      sample(1, const MetricKnown(15), 104);
      sample(2, const MetricKnown(3), 1);
      sample(2, const MetricKnown(7), 6);
      sample(2, const MetricKnown(2), 9);
      sample(2, const MetricUnavailable(), 9);
      final decode = harness
          .kind('session')
          .map((record) => record['drops_decode'])
          .toList();
      final render = harness
          .kind('session')
          .map((record) => record['drops_render'])
          .toList();
      expect(decode, ['unknown', 5, 'unknown', 4, 'unknown', 'unavailable']);
      expect(render, ['unknown', 4, 'unknown', 5, 3, 0]);
      harness.metrics.dispose();
    });
  });

  test('phases count preparing and real opening players per session', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      final first = harness.metrics.track();
      final second = harness.metrics.track();
      first.requested(1);
      async.elapse(const Duration(milliseconds: 400));
      first.admitted(1);
      second
        ..requested(1)
        ..admitted(1);
      expect(harness.metrics.preparing, 2);
      first.opening(1);
      second.opening(1);
      expect(harness.metrics.preparing, 0);
      expect(harness.metrics.opening, 2);
      first.ready(2, inputWidth: 640, inputHeight: 360);
      expect(harness.metrics.opening, 2);
      first
        ..playing(1)
        ..frameSignal(1)
        ..ready(1, inputWidth: 1920, inputHeight: 1080)
        ..textureSized(1, width: 960, height: 540)
        ..textureSized(1, width: 960, height: 540);
      expect(harness.metrics.opening, 1);
      second.ended(SessionEndReason.failure);
      expect(harness.metrics.opening, 0);
      expect(harness.phases(), [
        'request',
        'admit',
        'request',
        'admit',
        'open',
        'open',
        'playing',
        'frame_signal',
        'ready',
        'texture',
        'ended',
      ]);
      final ready = harness
          .kind('phase')
          .firstWhere((record) => record['phase'] == 'ready');
      expect(ready['since_request_ms'], 400);
      expect(ready['input_w'], 1920);
      first.sample(
        const SessionProbe(generation: 1, active: true, reconnects: 0),
      );
      final sample = harness.kind('session').single;
      expect(sample['queue_ms'], 400);
      expect(sample['texture_w'], 960);
      expect(sample['texture_basis'], 'requested');
      expect(sample['renderer'], 'unavailable');
      expect(sample['decoder'], 'unknown');
      expect(harness.kind('phase').last['reason'], 'failure');
      harness.metrics.dispose();
    });
  });

  test('frame timings keep ui and raster percentiles apart per window', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      expect(harness.registered, hasLength(1));
      harness.registered.single([
        for (var i = 1; i <= 20; i++)
          _frame(buildMicros: i * 1000, rasterMicros: i * 500),
      ]);
      harness.metrics.sampleProcess();
      final window = harness.kind('process').single;
      expect(window['frames'], 20);
      expect(window['ui_p50_ms'], 10.0);
      expect(window['ui_p95_ms'], 19.0);
      expect(window['raster_p50_ms'], 5.0);
      expect(window['raster_p95_ms'], 9.5);
      expect(window['rss_mib'], 64.0);
      expect(window['cpu_pct'], 'unavailable');
      async.elapse(const Duration(seconds: 1));
      harness.metrics.sampleProcess();
      final empty = harness.kind('process').last;
      expect(empty['frames'], 0);
      expect(empty['ui_p95_ms'], 'unknown');
      harness.metrics.dispose();
    });
  });

  test('delayed ticks keep the scheduled cadence', () {
    fakeAsync((async) {
      var skew = 0;
      final records = <Map<String, Object>>[];
      final metrics = SessionMetrics(
        enabled: true,
        clock: () => async.elapsed.inMilliseconds + skew,
        sink: records.add,
        addTimings: (_) {},
        removeTimings: (_) {},
        residentBytes: () => null,
      );
      final track = metrics.track();
      track.bindSampler(() async {
        track.sample(
          const SessionProbe(generation: 1, active: true, reconnects: 0),
        );
      });
      async.elapse(const Duration(seconds: 1));
      skew = 30;
      async.elapse(const Duration(seconds: 1));
      skew = 0;
      async.elapse(const Duration(seconds: 2));
      Iterable<Object?> times(String kind) => records
          .where((record) => record['kind'] == kind)
          .map((record) => record['t_ms']);
      expect(times('process'), [1000, 2030, 3000, 4000]);
      expect(times('session'), [1000, 2030, 3000, 4000]);
      metrics.dispose();
    });
  });

  test('frames observed while idle stay out of the next window', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      harness.registered.single([
        for (var i = 0; i < 5; i++) _frame(buildMicros: 1000, rasterMicros: 1),
      ]);
      final track = harness.metrics.track();
      harness.registered.single([_frame(buildMicros: 2000, rasterMicros: 1)]);
      async.elapse(const Duration(seconds: 1));
      final window = harness.kind('process').single;
      expect(window['frames'], 1);
      expect(window['ui_p95_ms'], 2.0);
      track.close();
      harness.metrics.dispose();
    });
  });

  test('legacy session records only synthetic ids and allowed fields', () {
    fakeAsync((async) {
      final harness = _Harness(async);
      final coordinator = RtspConnectionCoordinator(
        maxConcurrent: 1,
        spacing: Duration.zero,
        preparationTimeout: const Duration(minutes: 1),
      );
      coordinator.request();
      async.flushMicrotasks();
      final session = _session(coordinator);
      session.attachMetrics(harness.metrics.track());
      session.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3));
      session.pause();
      async.flushMicrotasks();
      session.disposeSession();
      async.flushMicrotasks();
      coordinator.dispose();
      harness.metrics.dispose();
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty);
      expect(harness.phases(), ['request', 'ended']);
      expect(harness.kind('session'), isNotEmpty);
      final session0 = harness.kind('session').first;
      expect(session0['session_id'], 1);
      expect(session0['active'], isFalse);
      expect(session0['decoder'], 'unknown');
      expect(session0['input_w'], 'unknown');
      for (final record in harness.records) {
        expect(
          _allowedKeys.containsAll(record.keys),
          isTrue,
          reason: '$record',
        );
        for (final value in record.values) {
          expect(value is num || value is bool || value is String, isTrue);
        }
      }
      final encoded = jsonEncode(harness.records);
      final camera = _syntheticCamera();
      for (final secret in [
        camera.id,
        camera.name,
        camera.host,
        camera.username,
        camera.mainPath,
        'senha-sintetica-123',
        'rtsp://',
        '8554',
      ]) {
        expect(encoded.contains(secret), isFalse, reason: secret);
      }
    });
  });

  test('legacy session behaves the same with metrics on and off', () {
    final off = _observeLegacy(enabled: false);
    final on = _observeLegacy(enabled: true);
    expect(off, isNotEmpty);
    expect(listEquals(on, off), isTrue, reason: 'on=$on off=$off');
    expect(off.last, 0);
  });
}
