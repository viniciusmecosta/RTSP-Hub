import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'engine_flags.dart';

class WindowsVideoQueue {
  WindowsVideoQueue({WindowsQueueMode? mode, MethodChannel? channel})
    : mode = mode ?? EngineFlags.current.windowsQueue,
      _channel = channel ?? defaultChannel;

  static const defaultChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );
  static const setQueueModeMethod = 'VideoOutputManager.SetQueueMode';

  static final WindowsVideoQueue current = WindowsVideoQueue();

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  final WindowsQueueMode mode;
  final MethodChannel _channel;
  Future<bool>? _configured;

  Future<bool> ensureConfigured() {
    if (!supported) return Future.value(false);
    return _configured ??= _apply();
  }

  Future<bool> _apply() async {
    try {
      await _channel.invokeMethod<void>(setQueueModeMethod, mode.name);
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } on FlutterError {
      return false;
    }
  }
}
