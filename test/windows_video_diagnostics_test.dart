import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.alexmercerind/media_kit_video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final records = <Map<String, Object>>[];
  late Future<Object?> Function() read;

  SessionMetrics start({bool enabled = true}) {
    final metrics = SessionMetrics(enabled: enabled, sink: records.add);
    metrics.track();
    metrics.track();
    return metrics;
  }

  setUp(() {
    calls.clear();
    records.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    read = () async => [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'VideoOutputManager.ReadDiagnostics') return read();
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('no native calls without both opt-ins or outside Windows', (
    tester,
  ) async {
    final off = start(enabled: false);
    await tester.pump(const Duration(seconds: 1));
    off.dispose();
    if (!SessionDiagnosticsFlag.enabled) {
      final metrics = start();
      await tester.pump(const Duration(seconds: 1));
      metrics.dispose();
    }
    expect(calls, isEmpty);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final linux = start();
    await tester.pump(const Duration(seconds: 1));
    linux.dispose();
    if (SessionDiagnosticsFlag.enabled) {
      expect(calls.first.method, 'VideoOutputManager.SetDiagnostics');
    } else {
      expect(calls, isEmpty);
    }
    debugDefaultTargetPlatformOverride = null;
  });

  if (!SessionDiagnosticsFlag.enabled) return;

  testWidgets(
    'polls once per tick across tracks and emits only output metrics',
    (tester) async {
      const timing = {
        'count': 2,
        'sum_us': 3000,
        'max_us': 2000,
        'p95_us': 2000,
      };
      read = () async => [
        {
          'output_id': 1,
          'renderer': 'hardware',
          'queue_depth_max': 3,
          'enqueued': 2,
          'queue': timing,
          'render': timing,
          'copy': timing,
          'handle': 'private',
          'name': 'private',
        },
        {
          'output_id': 2,
          'renderer': 'software',
          'angle_partial': true,
          'skipped_render': 2,
          'destroy_without_texture': true,
          'copy': {'count': 0, 'sum_us': 0, 'max_us': 0, 'p95_us': 0},
        },
        {
          'output_id': 3,
          'renderer': 'private',
          'queue': {'count': 'private'},
        },
        {'output_id': 'private'},
      ];
      final metrics = start();
      await tester.pump(const Duration(milliseconds: 999));
      expect(calls.single.method, 'VideoOutputManager.SetDiagnostics');
      expect(calls.single.arguments, true);
      await tester.pump(const Duration(milliseconds: 1));
      final outputs = records
          .where((record) => record['kind'] == 'video_output')
          .toList();
      expect(outputs, hasLength(3));
      expect(outputs.first['queue_ms'], 1.5);
      expect(outputs.first['copy_ms'], 1.5);
      expect(outputs.first['render_ms'], 1.5);
      expect(outputs.first['queue_depth_max'], 3);
      expect(outputs.first['queue_p95_us'], 2000);
      expect(outputs.first['queue_count'], 2);
      expect(outputs.first['renderer'], 'hardware');
      expect(outputs[1]['copy_ms'], 'unknown');
      expect(outputs[1]['angle_partial'], true);
      expect(outputs[1]['skipped_render'], 2);
      expect(outputs[1]['destroy_without_texture'], true);
      expect(jsonEncode(records), isNot(contains('private')));
      metrics.dispose();
      expect(calls.map((call) => call.method), [
        'VideoOutputManager.SetDiagnostics',
        'VideoOutputManager.ReadDiagnostics',
        'VideoOutputManager.SetDiagnostics',
      ]);
      expect(calls.last.arguments, false);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('skips overlapping polls and discards late responses', (
    tester,
  ) async {
    final pending = Completer<Object?>();
    read = () => pending.future;
    final metrics = start();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(
      calls.where((call) => call.method.endsWith('ReadDiagnostics')),
      hasLength(1),
    );
    metrics.dispose();
    pending.complete([
      {'output_id': 1},
    ]);
    await tester.pump();
    expect(records.any((record) => record['kind'] == 'video_output'), false);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('unavailable native diagnostics preserve the process ticker', (
    tester,
  ) async {
    read = () async => throw PlatformException(code: 'unavailable');
    final metrics = start();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(
      records.where((record) => record['kind'] == 'process'),
      hasLength(2),
    );
    metrics.dispose();
    debugDefaultTargetPlatformOverride = null;
  });
}
