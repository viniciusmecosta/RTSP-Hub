import 'engine_bridge.dart';
import 'engine_native_ffi.dart';
import 'isolate_engine_bridge.dart';

EngineBridge createEngineBridge({
  EngineFallbackLatch? latch,
  EngineClock? clock,
  EngineBridgeTimeouts timeouts = const EngineBridgeTimeouts(),
}) => IsolateEngineBridge(
  nativeFactory: createPlatformEngineNative,
  latch: latch,
  clock: clock,
  timeouts: timeouts,
);
