import 'engine_abi.dart';
import 'engine_bridge.dart';
import 'engine_native_ffi.dart';
import 'isolate_engine_bridge.dart';

EngineFallbackReason? engineBridgePreflightReason() =>
    EngineLibraryLoader.forCurrentPlatform().preflightReason();

EngineBridge createEngineBridge({
  EngineFallbackLatch? latch,
  EngineClock? clock,
  EngineBridgeTimeouts timeouts = const EngineBridgeTimeouts(),
}) {
  final effectiveLatch = latch ?? EngineFallbackLatch.process;
  if (effectiveLatch.reason case final reason?) {
    return UnavailableEngineBridge(reason, latch: effectiveLatch);
  }
  final unavailable = engineBridgePreflightReason();
  if (unavailable != null) {
    return UnavailableEngineBridge(unavailable, latch: effectiveLatch);
  }
  return IsolateEngineBridge(
    nativeFactory: createPlatformEngineNative,
    latch: effectiveLatch,
    clock: clock,
    timeouts: timeouts,
  );
}
