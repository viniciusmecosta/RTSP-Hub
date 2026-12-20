import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

enum TextureMode { legacy, cell }

enum WindowsQueueMode { legacy, latest }

enum EngineMode { legacy, shadow, rust }

@immutable
class EngineFlags {
  const EngineFlags({
    this.texture = TextureMode.cell,
    this.windowsQueue = WindowsQueueMode.latest,
    this.engine = EngineMode.rust,
    this.adaptive = true,
    this.openCap = true,
    this.deferThumbnails = true,
  });

  factory EngineFlags.parse({
    String texture = '',
    String windowsQueue = '',
    String engine = '',
    String adaptive = '',
    String openCap = '',
    String deferThumbnails = '',
  }) {
    const defaults = EngineFlags();
    T pick<T extends Enum>(List<T> values, String raw, T fallback) =>
        values.asNameMap()[raw.trim().toLowerCase()] ?? fallback;
    bool flag(String raw, bool fallback) => switch (raw.trim().toLowerCase()) {
      'true' => true,
      'false' => false,
      _ => fallback,
    };
    return EngineFlags(
      texture: pick(TextureMode.values, texture, defaults.texture),
      windowsQueue: pick(
        WindowsQueueMode.values,
        windowsQueue,
        defaults.windowsQueue,
      ),
      engine: pick(EngineMode.values, engine, defaults.engine),
      adaptive: flag(adaptive, defaults.adaptive),
      openCap: flag(openCap, defaults.openCap),
      deferThumbnails: flag(deferThumbnails, defaults.deferThumbnails),
    );
  }

  static const emergencyLegacy = EngineFlags(
    texture: TextureMode.legacy,
    windowsQueue: WindowsQueueMode.legacy,
    engine: EngineMode.legacy,
    adaptive: false,
    openCap: false,
    deferThumbnails: false,
  );

  static EngineFlags current = EngineFlags.parse(
    texture: const String.fromEnvironment('RTSP_TEXTURE'),
    windowsQueue: const String.fromEnvironment('RTSP_WIN_QUEUE'),
    engine: const String.fromEnvironment('RTSP_ENGINE'),
    adaptive: const String.fromEnvironment('RTSP_ADAPTIVE'),
    openCap: const String.fromEnvironment('RTSP_OPEN_CAP'),
    deferThumbnails: const String.fromEnvironment('RTSP_THUMB_DEFER'),
  );

  final TextureMode texture;
  final WindowsQueueMode windowsQueue;
  final EngineMode engine;
  final bool adaptive;
  final bool openCap;
  final bool deferThumbnails;

  EngineFlags copyWith({
    TextureMode? texture,
    WindowsQueueMode? windowsQueue,
    EngineMode? engine,
    bool? adaptive,
    bool? openCap,
    bool? deferThumbnails,
  }) => EngineFlags(
    texture: texture ?? this.texture,
    windowsQueue: windowsQueue ?? this.windowsQueue,
    engine: engine ?? this.engine,
    adaptive: adaptive ?? this.adaptive,
    openCap: openCap ?? this.openCap,
    deferThumbnails: deferThumbnails ?? this.deferThumbnails,
  );

  bool sizesTexturesOn(String operatingSystem) => switch (texture) {
    TextureMode.legacy => operatingSystem == 'linux',
    TextureMode.cell =>
      operatingSystem == 'linux' || operatingSystem == 'windows',
  };

  bool get sizesTextures =>
      !kIsWeb && sizesTexturesOn(Platform.operatingSystem);

  @override
  bool operator ==(Object other) =>
      other is EngineFlags &&
      other.texture == texture &&
      other.windowsQueue == windowsQueue &&
      other.engine == engine &&
      other.adaptive == adaptive &&
      other.openCap == openCap &&
      other.deferThumbnails == deferThumbnails;

  @override
  int get hashCode => Object.hash(
    texture,
    windowsQueue,
    engine,
    adaptive,
    openCap,
    deferThumbnails,
  );
}
