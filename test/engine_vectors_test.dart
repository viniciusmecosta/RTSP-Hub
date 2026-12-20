import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_decode_budget.dart';
import 'package:rtsp_hub/features/monitor/domain/monitor_paging_policy.dart';
import 'package:rtsp_hub/features/monitor/domain/reconnect_policy.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_buffer_policy.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_latency_guard.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_live_tuning.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_render_size.dart';

List<Map<String, Object?>> casesOf(String policy) {
  final doc = jsonDecode(
    File('test/fixtures/engine/$policy.json').readAsStringSync(),
  ) as Map<String, Object?>;
  if (doc['version'] != 1 || doc['policy'] != policy) {
    throw StateError('vetor inválido: $policy');
  }
  return (doc['cases'] as List).cast<Map<String, Object?>>();
}

Map<String, Object?>? sizeJson(RtspRenderSize? size) =>
    size == null ? null : {'width': size.width, 'height': size.height};

void main() {
  group('reconnect_policy', () {
    for (final c in casesOf('reconnect_policy')) {
      test(c['id'] as String, () {
        final delay = ReconnectPolicy.delayFor(
          c['consecutive_failures'] as int,
          jitterFactor: (c['jitter_permille'] as int) / 1000,
        );
        expect(delay.inMilliseconds, c['expected_delay_ms']);
      });
    }
  });

  group('rtsp_buffer_policy', () {
    for (final c in casesOf('rtsp_buffer_policy')) {
      test(c['id'] as String, () {
        expect(
          RtspBufferPolicy.bytesFor(
            targetMilliseconds: c['target_ms'] as int,
            mainStream: c['main_stream'] as bool,
          ),
          c['expected_bytes'],
        );
      });
    }
  });

  group('rtsp_render_size', () {
    for (final c in casesOf('rtsp_render_size')) {
      test(c['id'] as String, () {
        switch (c['op']) {
          case 'fit':
            final size = RtspRenderSize.fit(
              videoWidth: c['video_width'] as int,
              videoHeight: c['video_height'] as int,
              boxWidth: (c['box_width'] as num).toDouble(),
              boxHeight: (c['box_height'] as num).toDouble(),
            );
            expect(sizeJson(size), c['expected']);
          case 'close_to':
            final other = c['other'] as Map<String, Object?>?;
            final actual = RtspRenderSize(c['width'] as int, c['height'] as int)
                .closeTo(
                  other == null
                      ? null
                      : RtspRenderSize(
                          other['width'] as int,
                          other['height'] as int,
                        ),
                );
            expect(actual, c['expected']);
        }
      });
    }
  });

  group('rtsp_latency_guard', () {
    for (final c in casesOf('rtsp_latency_guard')) {
      test(c['id'] as String, () {
        final guard = RtspLatencyGuard(
          maxBufferedSeconds: (c['max_buffered_seconds'] as num).toDouble(),
          strikesToResync: c['strikes_to_resync'] as int,
        );
        for (final step in (c['steps'] as List).cast<Map<String, Object?>>()) {
          final buffered = step['buffered_seconds'] as num?;
          expect(
            guard.shouldResync(buffered?.toDouble()),
            step['expected_resync'],
          );
        }
      });
    }
  });

  group('monitor_paging_policy', () {
    for (final c in casesOf('monitor_paging_policy')) {
      test(c['id'] as String, () {
        expect(
          MonitorPagingPolicy.pageSize(
            cameraCount: c['camera_count'] as int,
            preference: c['preference'] as int,
            television: c['television'] as bool,
          ),
          c['expected_page_size'],
        );
      });
    }
  });

  group('rtsp_live_tuning', () {
    for (final c in casesOf('rtsp_live_tuning')) {
      test(c['id'] as String, () {
        final environment = Map<String, String>.from(c['environment'] as Map);
        expect(
          RtspLiveTuning.properties(
            protocolWhitelist: List<String>.from(
              c['protocol_whitelist'] as List,
            ),
          ),
          c['expected_properties'],
        );
        expect(
          RtspLiveTuning.hwdecOverride(environment),
          c['expected_hwdec_override'],
        );
        expect(
          RtspLiveTuning.softwareVideo(environment),
          c['expected_software_video'],
        );
      });
    }
  });

  group('rtsp_decode_budget', () {
    for (final c in casesOf('rtsp_decode_budget')) {
      test(c['id'] as String, () {
        fakeAsync((async) {
          final calls = <String>[];
          final mode = c['apply'] as String;
          final budget = RtspDecodeBudget(
            applySkipFrame: (value) {
              calls.add(value);
              return switch (mode) {
                'throw' => Future<void>.error(StateError('falha sintética')),
                'hang' => Completer<void>().future,
                _ => Future<void>.value(),
              };
            },
          );
          for (final step
              in (c['steps'] as List).cast<Map<String, Object?>>()) {
            switch (step['op']) {
              case 'set_background':
                budget.setBackground(step['value'] as bool);
              case 'elapse':
                async.elapse(Duration(milliseconds: step['ms'] as int));
              case 'dispose':
                budget.dispose();
            }
            async.flushMicrotasks();
            expect(calls, step['expected_calls']);
          }
        });
      });
    }
  });

  group('rtsp_connection_coordinator', () {
    for (final c in casesOf('rtsp_connection_coordinator')) {
      test(c['id'] as String, () {
        fakeAsync((async) {
          final coordinator = RtspConnectionCoordinator(
            maxConcurrent: c['max_concurrent'] as int,
            spacing: Duration(milliseconds: c['spacing_ms'] as int),
            preparationTimeout: Duration(
              milliseconds: c['preparation_timeout_ms'] as int,
            ),
          );
          final tickets = <String, RtspConnectionTicket>{};
          final leases = <String, RtspConnectionLease>{};
          final granted = <String>[];
          final rejected = <String>[];
          for (final step
              in (c['steps'] as List).cast<Map<String, Object?>>()) {
            switch (step['op']) {
              case 'request':
                final name = step['ticket'] as String;
                final ticket = coordinator.request(
                  priority: (step['priority'] as int?) ?? 0,
                );
                tickets[name] = ticket;
                ticket.ready.then((lease) {
                  if (lease == null) {
                    rejected.add(name);
                  } else {
                    leases[name] = lease;
                    granted.add(name);
                  }
                });
              case 'release':
                leases[step['ticket'] as String]?.release();
              case 'cancel':
                tickets[step['ticket'] as String]?.cancel();
              case 'elapse':
                async.elapse(Duration(milliseconds: step['ms'] as int));
              case 'dispose':
                coordinator.dispose();
            }
            async.flushMicrotasks();
            expect({
              'granted': List.of(granted),
              'rejected': List.of(rejected),
              'active': coordinator.activeConnections,
              'queued': coordinator.queuedConnections,
            }, step['expected']);
          }
        });
      });
    }
  });
}
