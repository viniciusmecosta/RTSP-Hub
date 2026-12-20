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
import 'package:rtsp_hub/features/monitor/domain/rtsp_failure_message.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_latency_guard.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_live_tuning.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_playback_health.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_render_size.dart';
import 'package:rtsp_hub/features/monitor/domain/stream_selection_policy.dart';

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

  group('stream_selection_policy', () {
    for (final c in casesOf('stream_selection_policy')) {
      test(c['id'] as String, () {
        switch (c['op']) {
          case 'use_main_stream':
            expect(
              StreamSelectionPolicy.useMainStream(
                resourceMode: c['resource_mode'] as String,
                defaultStreamMode: c['default_stream_mode'] as String,
                manualChoice: c['manual_choice'] as bool?,
                focused: c['focused'] as bool,
                hasSubStream: c['has_sub_stream'] as bool,
                upgradeFocusedStream: c['upgrade_focused_stream'] as bool,
              ),
              c['expected_main_stream'],
            );
          case 'upgrades_focused_stream':
            expect(
              StreamSelectionPolicy.upgradesFocusedStream(
                resourceMode: c['resource_mode'] as String,
                desktop: c['desktop'] as bool,
              ),
              c['expected_upgrade'],
            );
        }
      });
    }
  });

  group('rtsp_playback_health', () {
    for (final c in casesOf('rtsp_playback_health')) {
      test(c['id'] as String, () {
        final timeoutMs = c['stall_timeout_ms'] as int?;
        final health = RtspPlaybackHealth(
          stallTimeout: timeoutMs == null
              ? const Duration(seconds: 20)
              : Duration(milliseconds: timeoutMs),
        );
        for (final step in (c['steps'] as List).cast<Map<String, Object?>>()) {
          final now = Duration(milliseconds: step['now_ms'] as int);
          switch (step['op']) {
            case 'begin':
              health.begin(now);
            case 'position':
              health.positionChanged(
                Duration(milliseconds: step['position_ms'] as int),
                now,
              );
            case 'probe':
              expect(health.needsProbe(now), step['expected']);
            case 'stalled':
              expect(
                health.isStalled(
                  now,
                  playing: step['playing'] as bool,
                  buffering: step['buffering'] as bool,
                  videoPts: (step['video_pts'] as num?)?.toDouble(),
                  inputBytesPerSecond: (step['input_bytes_per_second'] as num?)
                      ?.toDouble(),
                  endOfStream: step['end_of_stream'] as bool,
                ),
                step['expected'],
              );
          }
        }
      });
    }
  });

  group('rtsp_failure_message', () {
    for (final c in casesOf('rtsp_failure_message')) {
      test(c['id'] as String, () {
        final message = c['message'] as String;
        final failure = switch (c['failure_kind']) {
          'format' => FormatException(message),
          'timeout' => TimeoutException(message),
          _ => Exception(message),
        };
        expect(
          RtspFailureMessage.canRetry(failure),
          c['expected_retry_eligible'],
        );
        expect(
          RtspFailureMessage.isAuthenticationFailure(failure),
          c['expected_authentication'],
        );
        expect(RtspFailureMessage.isDecodeError(failure), c['expected_decode']);
      });
    }
  });
}
