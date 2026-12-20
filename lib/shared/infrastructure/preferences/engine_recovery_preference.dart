import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

@immutable
final class LocalEnginePreferences {
  const LocalEnginePreferences({
    this.legacyEngine = false,
    this.adaptiveEnabled,
  });

  final bool legacyEngine;
  final bool? adaptiveEnabled;
}

class EngineRecoveryPreference {
  EngineRecoveryPreference({this._directory});

  static const fileName = 'engine_recovery.json';
  static const legacyKey = 'legacy_engine';
  static const adaptiveKey = 'adaptive_enabled';

  static final Map<String, Future<void>> _writeChains = {};
  static int _tempCounter = 0;

  final Directory? _directory;

  Future<File> _file() async {
    final override = _directory;
    final Directory directory;
    if (override != null) {
      directory = override;
    } else {
      final support = await getApplicationSupportDirectory();
      directory = Directory('${support.path}${Platform.pathSeparator}RTSPHub');
    }
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  Future<LocalEnginePreferences> _readFile(File file) async {
    try {
      if (!await file.exists()) return const LocalEnginePreferences();
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const LocalEnginePreferences();
      final legacy = decoded[legacyKey] == true;
      final rawAdaptive = decoded[adaptiveKey];
      final adaptive = rawAdaptive is bool ? rawAdaptive : null;
      return LocalEnginePreferences(
        legacyEngine: legacy,
        adaptiveEnabled: adaptive,
      );
    } on Object {
      return const LocalEnginePreferences();
    }
  }

  Future<LocalEnginePreferences> readAll() async {
    try {
      final file = await _file();
      return await _readFile(file);
    } on Object {
      return const LocalEnginePreferences();
    }
  }

  Future<bool> read() async => (await readAll()).legacyEngine;

  Future<bool?> readAdaptive() async => (await readAll()).adaptiveEnabled;

  Future<bool> write(bool legacyEngine) => _update(legacyEngine: legacyEngine);

  Future<bool> writeAdaptive(bool? enabled) =>
      _update(adaptiveEnabled: enabled, updateAdaptive: true);

  Future<bool> _update({
    bool? legacyEngine,
    bool? adaptiveEnabled,
    bool updateAdaptive = false,
  }) async {
    final File file;
    try {
      file = await _file();
    } on Object {
      return false;
    }
    final key = file.absolute.path;
    final previous = _writeChains[key] ?? Future<void>.value();
    final result = Completer<bool>();
    final next = previous.then((_) async {
      File? temporary;
      try {
        final current = await _readFile(file);
        final payload = <String, Object?>{
          legacyKey: legacyEngine ?? current.legacyEngine,
        };
        final nextAdaptive = updateAdaptive
            ? adaptiveEnabled
            : current.adaptiveEnabled;
        if (nextAdaptive != null) {
          payload[adaptiveKey] = nextAdaptive;
        }
        temporary = File('${file.path}.$pid.${_tempCounter++}.tmp');
        await temporary.writeAsString(jsonEncode(payload), flush: true);
        await temporary.rename(file.path);
        result.complete(true);
      } on Object {
        if (temporary != null) {
          await _deleteTemporary(temporary);
        }
        result.complete(false);
      }
    });
    _writeChains[key] = next;
    unawaited(
      next.whenComplete(() {
        if (identical(_writeChains[key], next)) {
          _writeChains.remove(key);
        }
      }),
    );
    return result.future;
  }

  static Future<void> _deleteTemporary(File temporary) async {
    try {
      if (await temporary.exists()) {
        await temporary.delete();
      }
    } on Object {
      return;
    }
  }
}

class EngineRecovery {
  EngineRecovery({
    EngineRecoveryPreference? preference,
    this.appliedAtLaunch = false,
    this.adaptiveAtLaunch,
  }) : _preference = preference ?? EngineRecoveryPreference(),
       requested = ValueNotifier(appliedAtLaunch),
       adaptiveOverride = ValueNotifier(adaptiveAtLaunch);

  static EngineRecovery instance = EngineRecovery();

  static Future<EngineRecovery> load({
    EngineRecoveryPreference? preference,
  }) async {
    final store = preference ?? EngineRecoveryPreference();
    final stored = await store.readAll();
    return instance = EngineRecovery(
      preference: store,
      appliedAtLaunch: stored.legacyEngine,
      adaptiveAtLaunch: stored.adaptiveEnabled,
    );
  }

  final EngineRecoveryPreference _preference;
  final bool appliedAtLaunch;
  final bool? adaptiveAtLaunch;
  final ValueNotifier<bool> requested;
  final ValueNotifier<bool?> adaptiveOverride;

  bool get restartPending => requested.value != appliedAtLaunch;

  Future<bool> request(bool legacyEngine) async {
    if (requested.value == legacyEngine) return true;
    final saved = await _preference.write(legacyEngine);
    if (saved) requested.value = legacyEngine;
    return saved;
  }

  Future<bool> requestAdaptive(bool? enabled) async {
    if (adaptiveOverride.value == enabled) return true;
    final saved = await _preference.writeAdaptive(enabled);
    if (saved) adaptiveOverride.value = enabled;
    return saved;
  }
}
