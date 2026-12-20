import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/shared/infrastructure/preferences/engine_recovery_preference.dart';

import 'global_connection_backup_test.dart'
    show MemoryRepository, MemoryCredentials;

void main() {
  late Directory directory;
  late EngineRecoveryPreference preference;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('engine-recovery-test');
    preference = EngineRecoveryPreference(directory: directory);
  });

  tearDown(() async {
    EngineRecovery.instance = EngineRecovery();
    await directory.delete(recursive: true);
  });

  File file() => File('${directory.path}/${EngineRecoveryPreference.fileName}');

  test('absent preference reads as disabled and creates nothing', () async {
    expect(await preference.read(), isFalse);
    expect(file().existsSync(), isFalse);
  });

  test('persists across instances with only the boolean', () async {
    expect(await preference.write(true), isTrue);
    expect(await EngineRecoveryPreference(directory: directory).read(), isTrue);
    expect(jsonDecode(file().readAsStringSync()), {'legacy_engine': true});
    expect(await preference.write(false), isTrue);
    expect(
      await EngineRecoveryPreference(directory: directory).read(),
      isFalse,
    );
  });

  test('corrupt or foreign content reads as disabled', () async {
    for (final content in [
      '',
      '{',
      '[]',
      '{"legacy_engine":"yes"}',
      '{"adaptive_enabled":"yes"}',
      'null',
    ]) {
      file().writeAsStringSync(content);
      final loaded = await preference.readAll();
      expect(loaded.legacyEngine, isFalse, reason: content);
      expect(loaded.adaptiveEnabled, isNull, reason: content);
    }
  });

  test('old json without adaptive key keeps default adaptive true', () async {
    file().writeAsStringSync(jsonEncode({'legacy_engine': true}));
    final recovery = await EngineRecovery.load(preference: preference);
    expect(recovery.appliedAtLaunch, isTrue);
    expect(recovery.adaptiveAtLaunch, isNull);
    expect(recovery.adaptiveOverride.value, isNull);
    expect(const EngineFlags().adaptive, isTrue);
    expect(const EngineFlags().copyWith(adaptive: false).adaptive, isFalse);
  });

  test('adaptive preference persists alongside legacy flag', () async {
    expect(await preference.writeAdaptive(false), isTrue);
    expect(jsonDecode(file().readAsStringSync()), {
      'legacy_engine': false,
      'adaptive_enabled': false,
    });
    expect(await preference.write(true), isTrue);
    expect(jsonDecode(file().readAsStringSync()), {
      'legacy_engine': true,
      'adaptive_enabled': false,
    });
    expect(await preference.writeAdaptive(null), isTrue);
    expect(jsonDecode(file().readAsStringSync()), {'legacy_engine': true});
  });

  test(
    'concurrent writes across instances serialize without temp leftovers',
    () async {
      final other = EngineRecoveryPreference(directory: directory);
      final results = await Future.wait([
        preference.write(true),
        other.writeAdaptive(false),
      ]);
      expect(results, everyElement(isTrue));
      expect(jsonDecode(file().readAsStringSync()), {
        'legacy_engine': true,
        'adaptive_enabled': false,
      });
      final leftovers = directory
          .listSync()
          .where((entry) => entry.path.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty);
    },
  );

  test('failed rename removes unique temp file and returns false', () async {
    final targetDir = await file().create(recursive: false);
    await targetDir.delete();
    await Directory(file().path).create();
    expect(await preference.write(true), isFalse);
    final leftovers = directory
        .listSync()
        .where((entry) => entry.path.endsWith('.tmp'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test('unwritable location reports failure and keeps the request', () async {
    final blocked = File('${directory.path}/blocked')..writeAsStringSync('');
    final recovery = EngineRecovery(
      preference: EngineRecoveryPreference(directory: Directory(blocked.path)),
    );
    expect(await recovery.request(true), isFalse);
    expect(recovery.requested.value, isFalse);
    expect(recovery.restartPending, isFalse);
  });

  test('load applies the stored value at launch and flags restart', () async {
    await preference.write(true);
    final recovery = await EngineRecovery.load(preference: preference);
    expect(identical(EngineRecovery.instance, recovery), isTrue);
    expect(recovery.appliedAtLaunch, isTrue);
    expect(recovery.requested.value, isTrue);
    expect(recovery.restartPending, isFalse);
    expect(await recovery.request(false), isTrue);
    expect(recovery.appliedAtLaunch, isTrue);
    expect(recovery.restartPending, isTrue);
    expect(await recovery.request(true), isTrue);
    expect(recovery.restartPending, isFalse);
    expect(await preference.read(), isTrue);
  });

  test('emergency flags force the legacy engine and disable improvements', () {
    const flags = EngineFlags.emergencyLegacy;
    expect(flags.engine, EngineMode.legacy);
    expect(flags.texture, TextureMode.legacy);
    expect(flags.windowsQueue, WindowsQueueMode.legacy);
    expect(flags.adaptive, isFalse);
    expect(flags.openCap, isFalse);
    expect(flags.deferThumbnails, isFalse);
    expect(flags.sizesTexturesOn('windows'), isFalse);
  });

  group('backup and profiles', () {
    late AppStore store;

    setUp(() async {
      store = AppStore(
        repository: MemoryRepository(),
        credentials: MemoryCredentials(),
      );
      await store.load();
    });

    tearDown(() => store.dispose());

    test('the preference never appears in any export', () async {
      EngineRecovery.instance = EngineRecovery(
        preference: preference,
        appliedAtLaunch: true,
      );
      await preference.write(true);
      await preference.writeAdaptive(false);
      await store.saveMonitorProfile(name: 'Casa');
      final exports = [
        store.exportMonitorProfiles(),
        await store.exportPortableProfiles(includeCredentials: true),
        await store.exportBackup(),
        await store.exportBackup(includeCredentials: true),
        store.exportConfiguration(),
        jsonEncode(store.config.toJson()),
      ];
      for (final text in exports) {
        expect(text, isNot(contains('legacy_engine')));
        expect(text, isNot(contains('adaptive_enabled')));
        expect(text, isNot(contains('engine_recovery')));
        expect(text, isNot(contains('emergency')));
      }
      expect(store.config.toJson().keys, isNot(contains('legacyEngine')));
      expect(store.config.toJson().keys, isNot(contains('adaptiveEnabled')));
    });

    test('importing an old backup keeps the stored preference', () async {
      await preference.write(true);
      final recovery = EngineRecovery(
        preference: preference,
        appliedAtLaunch: true,
      );
      EngineRecovery.instance = recovery;
      final backup = await store.exportBackup();
      expect(jsonDecode(backup), isNot(contains('legacy_engine')));
      expect(await store.importConfiguration(backup), isTrue);
      expect(recovery.requested.value, isTrue);
      expect(await preference.read(), isTrue);
    });

    test('importing a backup cannot switch the preference on or off', () async {
      final recovery = EngineRecovery(preference: preference);
      EngineRecovery.instance = recovery;
      final decoded = jsonDecode(await store.exportBackup()) as Map;
      decoded['legacy_engine'] = true;
      decoded['adaptive_enabled'] = false;
      (decoded['configuration'] as Map)['legacy_engine'] = true;
      (decoded['configuration'] as Map)['adaptive_enabled'] = false;
      (decoded['configuration']['settings'] as Map)['legacy_engine'] = true;
      (decoded['configuration']['settings'] as Map)['adaptive_enabled'] = false;
      expect(await store.importConfiguration(jsonEncode(decoded)), isTrue);
      expect(recovery.requested.value, isFalse);
      expect(recovery.adaptiveOverride.value, isNull);
      expect(await preference.read(), isFalse);
      expect(await preference.readAdaptive(), isNull);
      expect(file().existsSync(), isFalse);
    });

    test('saving the configuration leaves the preference file alone', () async {
      await preference.write(true);
      final before = file().readAsStringSync();
      await store.updateSettings(autoFullscreen: true);
      expect(file().readAsStringSync(), before);
    });
  });
}
