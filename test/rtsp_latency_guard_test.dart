import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_latency_guard.dart';

void main() {
  test('resyncs only after consecutive readings above the limit', () {
    final guard = RtspLatencyGuard();
    expect(guard.shouldResync(3.0), isFalse);
    expect(guard.shouldResync(3.5), isTrue);
    expect(guard.shouldResync(3.5), isFalse);
  });

  test('a healthy reading clears the strikes', () {
    final guard = RtspLatencyGuard();
    expect(guard.shouldResync(3.0), isFalse);
    expect(guard.shouldResync(0.4), isFalse);
    expect(guard.shouldResync(3.0), isFalse);
    expect(guard.shouldResync(null), isFalse);
  });
}
