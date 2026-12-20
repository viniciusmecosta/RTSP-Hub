import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge_factory_stub.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';

void main() {
  test('builds without FFI selecting legacy once', () async {
    final latch = EngineFallbackLatch();
    final bridge = createEngineBridge(latch: latch);
    final failure = await bridge.start(EngineConfig(epoch: EngineId.of(1)));
    expect(failure?.reason, EngineFallbackReason.unsupportedPlatform);
    expect(latch.reason, EngineFallbackReason.unsupportedPlatform);
    expect(bridge.state, EngineBridgeState.failed);
    expect(bridge.submit(const TickEvent()), EngineAdmission.rejected);
    await bridge.shutdown();
    expect(bridge.state, EngineBridgeState.closed);
  });
}
