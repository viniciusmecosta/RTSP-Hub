import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/frame_pacing.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/features/monitor/application/engine/windows_video_queue.dart';

class _NativeBackend extends Fake implements NativePlayer {
  _NativeBackend(this.events);

  final List<String> events;

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    events.add(property);
  }
}

class _FakePlayer extends Fake implements Player {
  _FakePlayer(this.backend);

  final _NativeBackend backend;

  @override
  PlatformPlayer? get platform => backend;
}

class _FakeFactory extends LegacyPlayerFactory {
  _FakeFactory(this.player);

  final _FakePlayer player;

  @override
  Player createPlayer(PlayerConfiguration configuration) => player;

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = FramePacing.defaultChannel;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('enables pacing once per process on Linux by default', () async {
    final pacing = FramePacing(flags: const EngineFlags());
    expect(await pacing.ensureConfigured(), isTrue);
    expect(await pacing.ensureConfigured(), isTrue);
    expect(calls, hasLength(1));
    expect(calls.single.method, FramePacing.setFramePacingMethod);
    expect(calls.single.arguments, true);
  });

  test('stays silent on Windows unless the flag turns it on', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(
      await FramePacing(flags: const EngineFlags()).ensureConfigured(),
      isFalse,
    );
    expect(calls, isEmpty);
    expect(
      await FramePacing(flags: const EngineFlags(framePacing: true))
          .ensureConfigured(),
      isTrue,
    );
    expect(calls.single.arguments, true);
  });

  test('stays silent when disabled or in emergency legacy mode', () async {
    for (final flags in [
      const EngineFlags(framePacing: false),
      EngineFlags.emergencyLegacy,
    ]) {
      expect(await FramePacing(flags: flags).ensureConfigured(), isFalse);
    }
    expect(calls, isEmpty);
  });

  test('never calls the channel on other platforms', () async {
    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.fuchsia,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final pacing = FramePacing(flags: const EngineFlags(framePacing: true));
      expect(await pacing.ensureConfigured(), isFalse, reason: platform.name);
    }
    expect(calls, isEmpty);
  });

  test('handles missing or failing plugin calls without throwing', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect(
      await FramePacing(flags: const EngineFlags()).ensureConfigured(),
      isFalse,
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'unavailable');
    });
    expect(
      await FramePacing(flags: const EngineFlags()).ensureConfigured(),
      isFalse,
    );
  });

  test('playback adapter enables pacing before tuning the player', () async {
    final events = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      events.add(call.method);
      return null;
    });
    final adapter = LegacyPlaybackAdapter(
      factory: _FakeFactory(_FakePlayer(_NativeBackend(events))),
      resolveStream: () => Uri.parse('rtsp://127.0.0.1/stream'),
      timeout: const Duration(seconds: 2),
      bufferSize: 1024 * 1024,
      windowsQueue: WindowsVideoQueue(),
      framePacing: FramePacing(flags: const EngineFlags()),
    );
    await adapter.prepare(liveTuning: false);
    expect(events.first, FramePacing.setFramePacingMethod);
    expect(events, contains('aid'));
  });
}
