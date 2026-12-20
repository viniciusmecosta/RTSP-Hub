import 'engine_abi.dart';
import 'engine_bridge.dart';

EngineBridge createEngineBridge({
  EngineFallbackLatch? latch,
  EngineClock? clock,
  EngineBridgeTimeouts timeouts = const EngineBridgeTimeouts(),
}) => UnavailableEngineBridge(
  EngineFallbackReason.unsupportedPlatform,
  latch: latch,
);
