import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/settings/application/engine_diagnostics_source.dart';
import 'package:rtsp_hub/features/settings/presentation/engine_adaptive_tile.dart';
import 'package:rtsp_hub/features/settings/presentation/engine_diagnostics_panel.dart';
import 'package:rtsp_hub/features/settings/presentation/engine_recovery_tile.dart';
import 'package:rtsp_hub/features/settings/presentation/engine_settings_section.dart';
import 'package:rtsp_hub/features/settings/presentation/settings_page.dart';
import 'package:rtsp_hub/shared/infrastructure/preferences/engine_recovery_preference.dart';

import 'global_connection_backup_test.dart'
    show MemoryRepository, MemoryCredentials;

class _MemoryPreference extends EngineRecoveryPreference {
  _MemoryPreference({this.stored = false});

  bool stored;
  bool? adaptiveStored;
  bool failWrites = false;
  int writes = 0;
  int adaptiveWrites = 0;
  Completer<bool>? writeGate;
  Completer<bool>? adaptiveWriteGate;

  @override
  Future<LocalEnginePreferences> readAll() async => LocalEnginePreferences(
    legacyEngine: stored,
    adaptiveEnabled: adaptiveStored,
  );

  @override
  Future<bool> read() async => stored;

  @override
  Future<bool?> readAdaptive() async => adaptiveStored;

  @override
  Future<bool> write(bool legacyEngine) async {
    final gate = writeGate;
    if (gate != null) {
      writes++;
      final result = await gate.future;
      if (result) stored = legacyEngine;
      return result;
    }
    if (failWrites) return false;
    writes++;
    stored = legacyEngine;
    return true;
  }

  @override
  Future<bool> writeAdaptive(bool? enabled) async {
    final gate = adaptiveWriteGate;
    if (gate != null) {
      adaptiveWrites++;
      final result = await gate.future;
      if (result) adaptiveStored = enabled;
      return result;
    }
    if (failWrites) return false;
    adaptiveWrites++;
    adaptiveStored = enabled;
    return true;
  }
}

class _FakeSource implements EngineDiagnosticsSource {
  _FakeSource([EngineDiagnosticsSnapshot? snapshot])
    : snapshot = snapshot ?? emptySnapshot();

  EngineDiagnosticsSnapshot snapshot;
  int reads = 0;

  static EngineDiagnosticsSnapshot emptySnapshot({
    EngineFlags flags = const EngineFlags(),
  }) => EngineDiagnosticsSnapshot(
    requestedMode: flags.engine,
    effectiveMode: flags.engine == EngineMode.legacy
        ? const MetricKnown(EngineMode.legacy)
        : const MetricUnavailable(),
    fallbackReason: null,
    flags: flags,
    live: false,
    sample: const MonitorMetricsSample(),
  );

  @override
  Future<EngineDiagnosticsSnapshot> read() async {
    reads++;
    return snapshot;
  }
}

Future<AppStore> _store(bool advanced) async {
  final store = AppStore(
    repository: MemoryRepository()
      ..value = AppConfiguration(
        simpleMode: !advanced,
        tutorialCompleted: true,
      ),
    credentials: MemoryCredentials(),
  );
  await store.load();
  return store;
}

Widget _page(
  AppStore store, {
  required _FakeSource source,
  required EngineRecovery recovery,
  EngineFlags? flags,
}) => AppScope(
  store: store,
  child: MaterialApp(
    home: Scaffold(
      body: SettingsPage(
        engineDiagnostics: source,
        engineRecovery: recovery,
        engineFlags: flags,
      ),
    ),
  ),
);

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pump();
}

void main() {
  late _MemoryPreference preference;
  late EngineRecovery recovery;

  setUp(() {
    preference = _MemoryPreference();
    recovery = EngineRecovery(preference: preference);
  });

  testWidgets('simple mode offers only the emergency switch', (tester) async {
    final store = await _store(false);
    addTearDown(store.dispose);
    final source = _FakeSource();
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    expect(find.text('Recuperação'), findsOneWidget);
    expect(find.text('Voltar ao motor legado'), findsOneWidget);
    expect(find.text('Diagnóstico do motor'), findsNothing);
    expect(find.text('Motor de vídeo'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(source.reads, 0);
  });

  testWidgets('advanced mode shows the collapsed panel without polling', (
    tester,
  ) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _FakeSource();
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    expect(find.text('Motor de vídeo'), findsOneWidget);
    expect(find.text('Motor solicitado'), findsNothing);
    await tester.pump(const Duration(seconds: 30));
    expect(source.reads, 0);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('polling runs only while the panel is expanded', (tester) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _FakeSource();
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    expect(source.reads, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 2));
    expect(source.reads, 3);
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    final frozen = source.reads;
    await tester.pump(const Duration(seconds: 20));
    expect(source.reads, frozen);
    expect(find.text('Motor solicitado'), findsNothing);
  });

  testWidgets('missing data reads as indisponível and never as zero', (
    tester,
  ) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    for (final label in [
      'Decodificador',
      'Renderizador',
      'FPS nominal',
      'FPS observado',
      'Câmeras abertas',
      'Reconectando',
      'Quadros perdidos',
      'Aberturas em andamento',
      'Aberturas na fila',
      'Adaptação',
      'Motor efetivo',
      'Motivo do retorno ao legado',
    ]) {
      final tile = find.ancestor(
        of: find.text(label),
        matching: find.byType(ListTile),
      );
      expect(
        find.descendant(of: tile, matching: find.text('indisponível')),
        findsOneWidget,
        reason: label,
      );
    }
    expect(find.textContaining('0.0'), findsNothing);
    expect(find.textContaining('Abra o monitor'), findsOneWidget);
  });

  testWidgets('shows engines, fallback reason, decoder and renderer apart', (
    tester,
  ) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _FakeSource(
      EngineDiagnosticsSnapshot(
        requestedMode: EngineMode.rust,
        effectiveMode: const MetricKnown(EngineMode.legacy),
        fallbackReason: EngineFallbackReason.libraryMissing,
        flags: const EngineFlags(),
        live: true,
        sample: MonitorMetricsSample.aggregate(
          hardwareDecoders: const ['vaapi', 'vaapi'],
          nominalFps: const [25, 15],
          droppedFrames: const [3, null],
          sessions: 2,
          reconnecting: 1,
          openingConnections: 1,
          queuedOpens: 0,
          renderer: 'software',
        ),
      ),
    );
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    String valueOf(String label) {
      final tile = find.ancestor(
        of: find.text(label),
        matching: find.byType(ListTile),
      );
      return tester
          .widget<Text>(
            find.descendant(of: tile, matching: find.byType(Text)).at(1),
          )
          .data!;
    }

    expect(valueOf('Motor solicitado'), 'Rust');
    expect(valueOf('Motor efetivo'), 'Legado');
    expect(
      valueOf('Motivo do retorno ao legado'),
      'biblioteca do motor ausente',
    );
    expect(valueOf('Decodificador'), 'GPU (vaapi)');
    expect(valueOf('Renderizador'), 'software');
    expect(valueOf('FPS nominal'), '20.0 fps');
    expect(valueOf('FPS observado'), 'indisponível');
    expect(valueOf('Câmeras abertas'), '2');
    expect(valueOf('Reconectando'), '1');
    expect(valueOf('Quadros perdidos'), '3');
    expect(valueOf('Aberturas na fila'), '0');
    expect(valueOf('Teto de aberturas'), 'ativo');
    expect(valueOf('Miniaturas adiadas'), 'ativo');
    expect(find.textContaining('Atualizado'), findsOneWidget);
  });

  testWidgets('failed read keeps the panel readable and recovers', (
    tester,
  ) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _ThrowingSource();
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    expect(find.text('Diagnóstico indisponível.'), findsOneWidget);
    source.fail = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('Motor solicitado'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the switch persists the request and asks for a restart', (
    tester,
  ) async {
    final store = await _store(false);
    addTearDown(store.dispose);
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    expect(find.textContaining('Reinicie o RTSP Hub'), findsNothing);
    await tester.tap(find.text('Voltar ao motor legado'));
    await tester.pumpAndSettle();
    expect(preference.stored, isTrue);
    expect(recovery.requested.value, isTrue);
    expect(find.textContaining('Reinicie o RTSP Hub para aplicar.'), findsOne);
    await tester.tap(find.text('Voltar ao motor legado'));
    await tester.pumpAndSettle();
    expect(preference.stored, isFalse);
    expect(find.textContaining('Reinicie o RTSP Hub'), findsNothing);
  });

  testWidgets('a failed save leaves the switch untouched and says so', (
    tester,
  ) async {
    final store = await _store(false);
    addTearDown(store.dispose);
    preference.failWrites = true;
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    await tester.tap(find.text('Voltar ao motor legado'));
    await tester.pumpAndSettle();
    expect(recovery.requested.value, isFalse);
    expect(
      find.text('Não foi possível salvar esta preferência.'),
      findsOneWidget,
    );
    expect(tester.widget<Switch>(find.byType(Switch).last).value, isFalse);
  });

  testWidgets('a stored request starts the switch on', (tester) async {
    final store = await _store(false);
    addTearDown(store.dispose);
    final active = EngineRecovery(
      preference: _MemoryPreference(stored: true),
      appliedAtLaunch: true,
    );
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: active),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    expect(tester.widget<Switch>(find.byType(Switch).last).value, isTrue);
    expect(find.textContaining('Reinicie o RTSP Hub'), findsNothing);
  });

  testWidgets('D-pad expands the panel and toggles the switch', (tester) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _FakeSource();
    await tester.pumpWidget(_page(store, source: source, recovery: recovery));
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    Focus.of(tester.element(find.text('Diagnóstico do motor'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(source.reads, greaterThanOrEqualTo(1));
    expect(find.text('Motor solicitado'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('Motor solicitado'), findsNothing);
    final tile = find.text('Voltar ao motor legado');
    await _scrollTo(tester, tile);
    Focus.of(tester.element(tile)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(recovery.requested.value, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Back leaves the page and stops the polling', (tester) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final source = _FakeSource();
    await tester.pumpWidget(
      AppScope(
        store: store,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SettingsPage(
                      engineDiagnostics: source,
                      engineRecovery: recovery,
                    ),
                  ),
                ),
                child: const Text('abrir'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    expect(source.reads, 1);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('abrir'), findsOneWidget);
    final frozen = source.reads;
    await tester.pump(const Duration(seconds: 30));
    expect(source.reads, frozen);
    expect(tester.takeException(), isNull);
  });

  testWidgets('semantics expose labels, values and the toggle state', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final store = await _store(true);
    addTearDown(store.dispose);
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    expect(
      find.bySemanticsLabel(RegExp(r'Motor solicitado\s+Rust')),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(RegExp(r'Decodificador\s+indisponível')),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(RegExp(r'Motivo do retorno ao legado')),
      findsOneWidget,
    );
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    final toggle = tester.getSemantics(
      find.ancestor(
        of: find.text('Voltar ao motor legado'),
        matching: find.byType(SwitchListTile),
      ),
    );
    expect(toggle.label, contains('Voltar ao motor legado'));
    expect(
      toggle,
      isSemantics(
        hasToggledState: true,
        isToggled: false,
        hasEnabledState: true,
        isEnabled: true,
      ),
    );
    handle.dispose();
  });

  testWidgets('narrow screens render the expanded panel without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = await _store(true);
    addTearDown(store.dispose);
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    await _scrollTo(tester, find.text('Diagnóstico do motor'));
    await tester.tap(find.text('Diagnóstico do motor'));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.text('Voltar ao motor legado'));
    expect(find.text('Ajustes ativos'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('applicability follows the platform', (tester) async {
    final windows = EngineDiagnosticsRows.from(
      _FakeSource.emptySnapshot(),
      operatingSystem: 'windows',
    );
    final android = EngineDiagnosticsRows.from(
      _FakeSource.emptySnapshot(),
      operatingSystem: 'android',
    );
    String valueOf(List<EngineDiagnosticsGroup> groups, String label) => groups
        .expand((group) => group.rows)
        .firstWhere((row) => row.label == label)
        .value;
    expect(
      valueOf(windows, 'Fila de vídeo no Windows'),
      'só o quadro mais recente',
    );
    expect(valueOf(windows, 'Textura por célula'), 'ativa');
    expect(
      valueOf(android, 'Fila de vídeo no Windows'),
      'não se aplica nesta plataforma',
    );
    expect(
      valueOf(android, 'Textura por célula'),
      'não se aplica nesta plataforma',
    );
    final legacy = EngineDiagnosticsRows.from(
      _FakeSource.emptySnapshot(flags: EngineFlags.emergencyLegacy),
      operatingSystem: 'linux',
    );
    expect(valueOf(legacy, 'Teto de aberturas'), 'desativado');
    expect(valueOf(legacy, 'Textura por célula'), 'ajustada pela plataforma');
    expect(valueOf(legacy, 'Motor efetivo'), 'Legado');
    expect(valueOf(legacy, 'Adaptação automática'), 'desativado');

    final fallback = EngineDiagnosticsRows.from(
      EngineDiagnosticsSnapshot(
        requestedMode: EngineMode.rust,
        effectiveMode: const MetricKnown(EngineMode.legacy),
        fallbackReason: EngineFallbackReason.libraryMissing,
        flags: const EngineFlags(adaptive: true),
        live: true,
        sample: const MonitorMetricsSample(),
      ),
      operatingSystem: 'linux',
    );
    expect(valueOf(fallback, 'Adaptação automática'), 'desativado');

    final disabledByOperator = EngineDiagnosticsRows.from(
      EngineDiagnosticsSnapshot(
        requestedMode: EngineMode.rust,
        effectiveMode: const MetricKnown(EngineMode.rust),
        fallbackReason: null,
        flags: const EngineFlags(adaptive: true),
        live: true,
        sample: MonitorMetricsSample.aggregate(
          engine: const MonitorEngineDiagnostics(
            requestedMode: EngineMode.rust,
            effectiveMode: EngineMode.rust,
            adaptiveEnabled: false,
          ),
          hardwareDecoders: const [],
          nominalFps: const [],
          droppedFrames: const [],
          sessions: 1,
          reconnecting: 0,
          adaptation: 'Desligada pelo operador',
        ),
      ),
      operatingSystem: 'linux',
    );
    expect(valueOf(disabledByOperator, 'Adaptação automática'), 'desativado');

    final unknownMode = EngineDiagnosticsRows.from(
      _FakeSource.emptySnapshot(flags: const EngineFlags(adaptive: true)),
      operatingSystem: 'linux',
    );
    expect(valueOf(unknownMode, 'Adaptação automática'), 'indisponível');

    final closedAfterDisable = EngineDiagnosticsRows.from(
      EngineDiagnosticsSnapshot(
        requestedMode: EngineMode.rust,
        effectiveMode: const MetricKnown(EngineMode.rust),
        fallbackReason: null,
        flags: const EngineFlags(adaptive: false),
        live: false,
        sample: MonitorMetricsSample.aggregate(
          engine: const MonitorEngineDiagnostics(
            requestedMode: EngineMode.rust,
            effectiveMode: EngineMode.rust,
            adaptiveEnabled: true,
          ),
          hardwareDecoders: const [],
          nominalFps: const [],
          droppedFrames: const [],
          sessions: 1,
          reconnecting: 0,
        ),
      ),
      operatingSystem: 'linux',
    );
    expect(valueOf(closedAfterDisable, 'Adaptação automática'), 'desativado');
  });

  testWidgets(
    'adaptive switch persists, handles D-pad and locks while saving',
    (tester) async {
      final store = await _store(true);
      addTearDown(store.dispose);
      final source = _FakeSource();
      await tester.pumpWidget(
        _page(
          store,
          source: source,
          recovery: recovery,
          flags: const EngineFlags(engine: EngineMode.rust),
        ),
      );
      await tester.pump();
      final tile = find.byType(EngineAdaptiveTile);
      await _scrollTo(tester, tile);
      final adaptiveSwitch = find.descendant(
        of: tile,
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(adaptiveSwitch).value, isTrue);

      final gate = Completer<bool>();
      preference.adaptiveWriteGate = gate;
      Focus.of(
        tester.element(
          find.descendant(
            of: tile,
            matching: find.text('Adaptação automática'),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(preference.adaptiveWrites, 1);
      expect(tester.widget<Switch>(adaptiveSwitch).onChanged, isNull);
      await tester.tap(adaptiveSwitch);
      await tester.pump();
      expect(preference.adaptiveWrites, 1);
      gate.complete(true);
      await tester.pumpAndSettle();
      preference.adaptiveWriteGate = null;
      expect(preference.adaptiveStored, isFalse);
      expect(recovery.adaptiveOverride.value, isFalse);
      expect(tester.widget<Switch>(adaptiveSwitch).value, isFalse);
      expect(tester.widget<Switch>(adaptiveSwitch).onChanged, isNotNull);
    },
  );

  testWidgets('adaptive switch is disabled in emergency legacy mode', (
    tester,
  ) async {
    final store = await _store(true);
    addTearDown(store.dispose);
    final emergency = EngineRecovery(
      preference: _MemoryPreference(stored: true),
      appliedAtLaunch: true,
    );
    await tester.pumpWidget(
      AppScope(
        store: store,
        child: MaterialApp(
          home: Scaffold(
            body: EngineSettingsSection(
              advanced: true,
              diagnostics: _FakeSource(),
              recovery: emergency,
              flags: EngineFlags.emergencyLegacy,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final adaptiveSwitch = find.descendant(
      of: find.byType(EngineAdaptiveTile),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(adaptiveSwitch).value, isFalse);
    expect(tester.widget<Switch>(adaptiveSwitch).onChanged, isNull);
    expect(
      find.textContaining('Indisponível no modo legado de emergência'),
      findsOneWidget,
    );
  });

  testWidgets('recovery switch blocks concurrent taps while saving', (
    tester,
  ) async {
    final store = await _store(false);
    addTearDown(store.dispose);
    final gate = Completer<bool>();
    preference.writeGate = gate;
    await tester.pumpWidget(
      _page(store, source: _FakeSource(), recovery: recovery),
    );
    await tester.pump();
    final tile = find.byType(EngineRecoveryTile);
    await _scrollTo(tester, tile);
    final recoverySwitch = find.descendant(
      of: tile,
      matching: find.byType(Switch),
    );
    await tester.tap(recoverySwitch);
    await tester.pump();
    expect(preference.writes, 1);
    expect(tester.widget<Switch>(recoverySwitch).onChanged, isNull);
    await tester.tap(recoverySwitch);
    await tester.pump();
    expect(preference.writes, 1);
    gate.complete(true);
    await tester.pumpAndSettle();
    preference.writeGate = null;
    expect(recovery.requested.value, isTrue);
    expect(tester.widget<Switch>(recoverySwitch).onChanged, isNotNull);
  });

  group('live source', () {
    test('without a monitor it infers only what is certain', () async {
      final feed = EngineDiagnosticsFeed();
      final rust = await LiveEngineDiagnosticsSource(
        feed: feed,
        flags: () => const EngineFlags(),
        lastEngine: () => null,
      ).read();
      expect(rust.requestedMode, EngineMode.rust);
      expect(rust.effectiveMode, isA<MetricUnavailable<EngineMode>>());
      expect(rust.live, isFalse);
      final legacy = await LiveEngineDiagnosticsSource(
        feed: feed,
        flags: () => EngineFlags.emergencyLegacy,
        lastEngine: () => null,
      ).read();
      expect(legacy.effectiveMode, const MetricKnown(EngineMode.legacy));
    });

    test(
      'attached monitor is refreshed and detaches into a last sample',
      () async {
        final feed = EngineDiagnosticsFeed();
        var refreshed = 0;
        var sessions = 2;
        final token = feed.attach(
          peek: () => MonitorMetricsSample.aggregate(
            engine: const MonitorEngineDiagnostics(
              requestedMode: EngineMode.rust,
              effectiveMode: EngineMode.rust,
            ),
            hardwareDecoders: const [],
            nominalFps: const [],
            droppedFrames: const [],
            sessions: sessions,
            reconnecting: 0,
          ),
          refresh: () async => refreshed++,
        );
        final source = LiveEngineDiagnosticsSource(
          feed: feed,
          flags: () => const EngineFlags(),
          lastEngine: () => null,
        );
        final live = await source.read();
        expect(refreshed, 1);
        expect(live.live, isTrue);
        expect(live.effectiveMode, const MetricKnown(EngineMode.rust));
        expect(live.sample.sessions, const MetricKnown(2));
        expect(live.sample.decoder, isA<MetricUnavailable<String>>());
        sessions = 4;
        feed.detach(token);
        final stale = await source.read();
        expect(refreshed, 1);
        expect(stale.live, isFalse);
        expect(stale.sample.sessions, const MetricKnown(4));
        feed.detach(Object());
        expect((await source.read()).sample.sessions, const MetricKnown(4));
      },
    );

    test('a failing monitor reader falls back to the last sample', () async {
      final feed = EngineDiagnosticsFeed();
      feed.attach(
        peek: () => throw StateError('closed'),
        refresh: () async => throw StateError('closed'),
      );
      final snapshot = await LiveEngineDiagnosticsSource(
        feed: feed,
        flags: () => const EngineFlags(),
        lastEngine: () => null,
      ).read();
      expect(snapshot.live, isFalse);
      expect(snapshot.sample.sessions, isA<MetricUnavailable<int>>());
    });

    test('aggregate handles mixed decoders and empty inputs', () {
      final mixed = MonitorMetricsSample.aggregate(
        hardwareDecoders: const ['no', 'vaapi', null, ''],
        nominalFps: const [0, double.nan, null],
        droppedFrames: const [],
        sessions: 0,
        reconnecting: 0,
      );
      expect(mixed.decoder, const MetricKnown('Misto: 1 em GPU, 1 em CPU'));
      expect(mixed.fpsNominal, isA<MetricUnavailable<double>>());
      expect(mixed.droppedFrames, isA<MetricUnavailable<int>>());
      expect(mixed.sessions, const MetricKnown(0));
      final cpu = MonitorMetricsSample.aggregate(
        hardwareDecoders: const ['no', 'no'],
        nominalFps: const [],
        droppedFrames: const [0],
        sessions: 2,
        reconnecting: 0,
      );
      expect(cpu.decoder, const MetricKnown('CPU'));
      expect(cpu.droppedFrames, const MetricKnown(0));
    });
  });
}

class _ThrowingSource extends _FakeSource {
  bool fail = true;

  @override
  Future<EngineDiagnosticsSnapshot> read() {
    if (fail) return Future.error(StateError('offline'));
    return super.read();
  }
}
