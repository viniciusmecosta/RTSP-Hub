import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

class EngineRecoveryPreference {
  EngineRecoveryPreference({this._directory});

  static const fileName = 'engine_recovery.json';
  static const legacyKey = 'legacy_engine';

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

  Future<bool> read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return false;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map && decoded[legacyKey] == true;
    } on Object {
      return false;
    }
  }

  Future<bool> write(bool legacyEngine) async {
    try {
      final file = await _file();
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(
        jsonEncode({legacyKey: legacyEngine}),
        flush: true,
      );
      await temporary.rename(file.path);
      return true;
    } on Object {
      return false;
    }
  }
}

class EngineRecovery {
  EngineRecovery({
    EngineRecoveryPreference? preference,
    this.appliedAtLaunch = false,
  }) : _preference = preference ?? EngineRecoveryPreference(),
       requested = ValueNotifier(appliedAtLaunch);

  static EngineRecovery instance = EngineRecovery();

  static Future<EngineRecovery> load({
    EngineRecoveryPreference? preference,
  }) async {
    final store = preference ?? EngineRecoveryPreference();
    final stored = await store.read();
    return instance = EngineRecovery(
      preference: store,
      appliedAtLaunch: stored,
    );
  }

  final EngineRecoveryPreference _preference;
  final bool appliedAtLaunch;
  final ValueNotifier<bool> requested;

  bool get restartPending => requested.value != appliedAtLaunch;

  Future<bool> request(bool legacyEngine) async {
    if (requested.value == legacyEngine) return true;
    final saved = await _preference.write(legacyEngine);
    if (saved) requested.value = legacyEngine;
    return saved;
  }
}
