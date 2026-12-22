import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';

void main() {
  test('absent defines enable cell textures, latest queue, rust engine and adaptive', () {
    expect(
      EngineFlags.parse(),
      const EngineFlags(
        texture: TextureMode.cell,
        windowsQueue: WindowsQueueMode.latest,
        engine: EngineMode.rust,
        adaptive: true,
        openCap: true,
        deferThumbnails: true,
      ),
    );
  });

  test('parses every accepted value', () {
    for (final mode in TextureMode.values) {
      expect(EngineFlags.parse(texture: mode.name).texture, mode);
    }
    for (final mode in WindowsQueueMode.values) {
      expect(EngineFlags.parse(windowsQueue: mode.name).windowsQueue, mode);
    }
    for (final mode in EngineMode.values) {
      expect(EngineFlags.parse(engine: mode.name).engine, mode);
    }
    expect(EngineFlags.parse(adaptive: 'true').adaptive, isTrue);
    expect(EngineFlags.parse(adaptive: 'false').adaptive, isFalse);
    expect(EngineFlags.parse(adaptive: 'nao').adaptive, isTrue);
    expect(EngineFlags.parse(openCap: 'false').openCap, isFalse);
    expect(EngineFlags.parse(openCap: ' TRUE ').openCap, isTrue);
    expect(EngineFlags.parse(openCap: 'nao').openCap, isTrue);
    expect(
      EngineFlags.parse(deferThumbnails: 'false').deferThumbnails,
      isFalse,
    );
    expect(EngineFlags.parse(deferThumbnails: ' True').deferThumbnails, isTrue);
    expect(EngineFlags.parse(deferThumbnails: '0').deferThumbnails, isTrue);
  });

  test('frame pacing follows the platform default unless set', () {
    bool on(EngineFlags flags, TargetPlatform platform) =>
        flags.framePacingOn(platform);
    final absent = EngineFlags.parse(framePacing: 'nao');
    expect(absent, const EngineFlags());
    expect(on(absent, TargetPlatform.linux), isTrue);
    expect(on(absent, TargetPlatform.windows), isFalse);
    final enabled = EngineFlags.parse(framePacing: ' TRUE ');
    final disabled = EngineFlags.parse(framePacing: 'false');
    for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
      expect(on(enabled, platform), isTrue, reason: platform.name);
      expect(on(disabled, platform), isFalse, reason: platform.name);
      expect(on(EngineFlags.emergencyLegacy, platform), isFalse);
    }
    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.fuchsia,
    ]) {
      expect(on(enabled, platform), isFalse, reason: platform.name);
    }
    expect(enabled, isNot(const EngineFlags()));
    expect(const EngineFlags().copyWith(framePacing: false), disabled);
  });

  test('tolerates case and surrounding spaces', () {
    final flags = EngineFlags.parse(
      texture: ' LEGACY ',
      windowsQueue: 'Legacy',
      engine: ' Rust',
      adaptive: 'TRUE ',
    );
    expect(
      flags,
      const EngineFlags(
        texture: TextureMode.legacy,
        windowsQueue: WindowsQueueMode.legacy,
        engine: EngineMode.rust,
        adaptive: true,
      ),
    );
  });

  test('invalid values fall back to the defaults', () {
    expect(
      EngineFlags.parse(
        texture: 'celula',
        windowsQueue: '1',
        engine: 'native',
        adaptive: 'yes',
      ),
      const EngineFlags(),
    );
  });

  test('legacy textures keep the base platform behaviour', () {
    const flags = EngineFlags(texture: TextureMode.legacy);
    expect(flags.sizesTexturesOn('linux'), isTrue);
    for (final os in ['windows', 'android', 'macos', 'ios', 'fuchsia']) {
      expect(flags.sizesTexturesOn(os), isFalse, reason: os);
    }
  });

  test('cell textures cover Linux and Windows but not Android', () {
    const flags = EngineFlags();
    expect(flags.sizesTexturesOn('linux'), isTrue);
    expect(flags.sizesTexturesOn('windows'), isTrue);
    for (final os in ['android', 'macos', 'ios', 'fuchsia']) {
      expect(flags.sizesTexturesOn(os), isFalse, reason: os);
    }
  });
}
