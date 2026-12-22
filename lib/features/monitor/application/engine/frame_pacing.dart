import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'engine_flags.dart';

class FramePacing {
  FramePacing({EngineFlags? flags, MethodChannel? channel})
    : _flags = flags ?? EngineFlags.current,
      _channel = channel ?? defaultChannel;

  static const defaultChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );
  static const setFramePacingMethod = 'VideoOutputManager.SetFramePacing';

  static final FramePacing current = FramePacing();

  final EngineFlags _flags;
  final MethodChannel _channel;
  Future<bool>? _configured;

  bool get enabled => !kIsWeb && _flags.framePacingOn(defaultTargetPlatform);

  Future<bool> ensureConfigured() {
    if (!enabled) return Future.value(false);
    return _configured ??= _apply();
  }

  Future<bool> _apply() async {
    try {
      await _channel.invokeMethod<void>(setFramePacingMethod, true);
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
