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
    this.framePacing,
  });

  factory EngineFlags.parse({
    String texture = '',
    String windowsQueue = '',
    String engine = '',
    String adaptive = '',
    String openCap = '',
    String deferThumbnails = '',
    String framePacing = '',
  }) {
    const defaults = EngineFlags();
    T pick<T extends Enum>(List<T> values, String raw, T fallback) =>
        values.asNameMap()[raw.trim().toLowerCase()] ?? fallback;
    bool? choice(String raw) => switch (raw.trim().toLowerCase()) {
      'true' => true,
      'false' => false,
      _ => null,
    };
    bool flag(String raw, bool fallback) => choice(raw) ?? fallback;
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
      framePacing: choice(framePacing),
    );
  }

  static const emergencyLegacy = EngineFlags(
    texture: TextureMode.legacy,
    windowsQueue: WindowsQueueMode.legacy,
    engine: EngineMode.legacy,
    adaptive: false,
    openCap: false,
    deferThumbnails: false,
    framePacing: false,
  );

  static EngineFlags current = EngineFlags.parse(
    texture: const String.fromEnvironment('RTSP_TEXTURE'),
    windowsQueue: const String.fromEnvironment('RTSP_WIN_QUEUE'),
    engine: const String.fromEnvironment('RTSP_ENGINE'),
    adaptive: const String.fromEnvironment('RTSP_ADAPTIVE'),
    openCap: const String.fromEnvironment('RTSP_OPEN_CAP'),
    deferThumbnails: const String.fromEnvironment('RTSP_THUMB_DEFER'),
    framePacing: const String.fromEnvironment('RTSP_FRAME_PACING'),
  );

  final TextureMode texture;
  final WindowsQueueMode windowsQueue;
  final EngineMode engine;
  final bool adaptive;
  final bool openCap;
  final bool deferThumbnails;
  final bool? framePacing;

  EngineFlags copyWith({
    TextureMode? texture,
    WindowsQueueMode? windowsQueue,
    EngineMode? engine,
    bool? adaptive,
    bool? openCap,
    bool? deferThumbnails,
    bool? framePacing,
  }) => EngineFlags(
    texture: texture ?? this.texture,
    windowsQueue: windowsQueue ?? this.windowsQueue,
    engine: engine ?? this.engine,
    adaptive: adaptive ?? this.adaptive,
    openCap: openCap ?? this.openCap,
    deferThumbnails: deferThumbnails ?? this.deferThumbnails,
    framePacing: framePacing ?? this.framePacing,
  );

  bool framePacingOn(TargetPlatform platform) => switch (platform) {
    TargetPlatform.linux => framePacing ?? true,
    TargetPlatform.windows => framePacing ?? false,
    _ => false,
  };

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
      other.deferThumbnails == deferThumbnails &&
      other.framePacing == framePacing;

  @override
  int get hashCode => Object.hash(
    texture,
    windowsQueue,
    engine,
    adaptive,
    openCap,
    deferThumbnails,
    framePacing,
  );
}
