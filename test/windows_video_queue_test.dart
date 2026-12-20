import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/features/monitor/application/engine/windows_video_queue.dart';

class _NativeBackend extends Fake implements NativePlayer {
  final calls = <String>[];

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    calls.add('$property=$value');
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
  const channel = WindowsVideoQueue.defaultChannel;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late Future<Object?> Function(MethodCall call) handler;

  setUp(() {
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    handler = (call) async => null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('forwards default latest mode once on Windows', () async {
    final queue = WindowsVideoQueue();
    expect(queue.mode, EngineFlags.current.windowsQueue);
    expect(await queue.ensureConfigured(), isTrue);
    expect(await queue.ensureConfigured(), isTrue);
    expect(calls, hasLength(1));
    expect(calls.single.method, WindowsVideoQueue.setQueueModeMethod);
    expect(calls.single.arguments, EngineFlags.current.windowsQueue.name);
  });

  test('forwards explicit legacy and latest modes to the plugin', () async {
    for (final mode in WindowsQueueMode.values) {
      calls.clear();
      final queue = WindowsVideoQueue(mode: mode);
      expect(await queue.ensureConfigured(), isTrue);
      expect(calls, hasLength(1));
      expect(calls.single.method, WindowsVideoQueue.setQueueModeMethod);
      expect(calls.single.arguments, mode.name);
    }
  });

  test('does not invoke the channel outside Windows', () async {
    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.android,
      TargetPlatform.macOS,
      TargetPlatform.iOS,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final queue = WindowsVideoQueue(mode: WindowsQueueMode.legacy);
      expect(await queue.ensureConfigured(), isFalse, reason: platform.name);
    }
    expect(calls, isEmpty);
  });

  test('handles missing or failing plugin calls without throwing', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect(await WindowsVideoQueue().ensureConfigured(), isFalse);

    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(code: 'unavailable');
    });
    expect(
      await WindowsVideoQueue(mode: WindowsQueueMode.legacy).ensureConfigured(),
      isFalse,
    );
    expect(calls, hasLength(1));
  });

  test('playback adapter configures the Windows queue during prepare', () async {
    final backend = _NativeBackend();
    final player = _FakePlayer(backend);
    final events = <String>[];
    handler = (call) async {
      events.add('${call.method}:${call.arguments}');
      return null;
    };
    final adapter = LegacyPlaybackAdapter(
      factory: _FakeFactory(player),
      resolveStream: () => Uri.parse('rtsp://127.0.0.1/stream'),
      timeout: const Duration(seconds: 2),
      bufferSize: 1024 * 1024,
      windowsQueue: WindowsVideoQueue(mode: WindowsQueueMode.legacy),
    );
    await adapter.prepare(liveTuning: false);
    expect(events, ['VideoOutputManager.SetQueueMode:legacy']);
    expect(backend.calls, contains('aid=no'));
  });
}
