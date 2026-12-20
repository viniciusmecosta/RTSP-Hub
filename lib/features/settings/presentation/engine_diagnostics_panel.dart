import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../../monitor/application/diagnostics/session_metrics.dart';
import '../../monitor/application/engine/bridge/engine_abi.dart';
import '../../monitor/application/engine/engine_flags.dart';
import '../application/engine_diagnostics_source.dart';

class EngineDiagnosticsPanel extends StatefulWidget {
  const EngineDiagnosticsPanel({
    this.source,
    this.recovery,
    this.refreshInterval = const Duration(seconds: 2),
    this.operatingSystem,
    super.key,
  });

  final EngineDiagnosticsSource? source;
  final EngineRecovery? recovery;
  final Duration refreshInterval;
  final String? operatingSystem;

  @override
  State<EngineDiagnosticsPanel> createState() => _EngineDiagnosticsPanelState();
}

class _EngineDiagnosticsPanelState extends State<EngineDiagnosticsPanel> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) => Card(
    clipBehavior: Clip.antiAlias,
    child: ExpansionTile(
      leading: const Icon(Icons.monitor_heart_outlined),
      title: const Text('Diagnóstico do motor'),
      subtitle: const Text(
        'Motor de vídeo, decodificação, quadros por segundo e ajustes ativos.',
      ),
      onExpansionChanged: (value) => setState(() => _expanded = value),
      children: [
        if (_expanded)
          EngineDiagnosticsBody(
            source:
                widget.source ??
                LiveEngineDiagnosticsSource(recovery: widget.recovery),
            refreshInterval: widget.refreshInterval,
            operatingSystem: widget.operatingSystem,
          ),
      ],
    ),
  );
}

class EngineDiagnosticsBody extends StatefulWidget {
  const EngineDiagnosticsBody({
    required this.source,
    required this.refreshInterval,
    this.operatingSystem,
    super.key,
  });

  final EngineDiagnosticsSource source;
  final Duration refreshInterval;
  final String? operatingSystem;

  @override
  State<EngineDiagnosticsBody> createState() => _EngineDiagnosticsBodyState();
}

class _EngineDiagnosticsBodyState extends State<EngineDiagnosticsBody>
    with WidgetsBindingObserver {
  Timer? _timer;
  EngineDiagnosticsSnapshot? _snapshot;
  bool _reading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  void _start() {
    _timer?.cancel();
    unawaited(_read());
    _timer = Timer.periodic(widget.refreshInterval, (_) => unawaited(_read()));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _start();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  Future<void> _read() async {
    if (_reading || !mounted) return;
    _reading = true;
    try {
      final snapshot = await widget.source.read();
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _failed = false;
      });
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    if (snapshot == null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          _failed ? 'Diagnóstico indisponível.' : 'Lendo o estado do motor…',
        ),
      );
    }
    final rows = EngineDiagnosticsRows.from(
      snapshot,
      operatingSystem: widget.operatingSystem,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in rows)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Semantics(
                  header: true,
                  child: Text(
                    group.title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ),
              for (final row in group.rows)
                MergeSemantics(
                  child: ListTile(
                    dense: true,
                    title: Text(row.label),
                    subtitle: Text(row.value),
                  ),
                ),
            ],
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Text(
            _footnote(snapshot),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }

  String _footnote(EngineDiagnosticsSnapshot snapshot) {
    if (_failed) return 'Última leitura falhou. Tentando novamente.';
    if (snapshot.live) return 'Atualizado a cada poucos segundos.';
    if (snapshot.sample.sessions is MetricKnown<int>) {
      return 'Monitor fechado. Valores do último estado conhecido.';
    }
    return 'Abra o monitor para medir decodificação e quadros por segundo.';
  }
}

@immutable
final class EngineDiagnosticsRow {
  const EngineDiagnosticsRow(this.label, this.value);

  final String label;
  final String value;
}

@immutable
final class EngineDiagnosticsGroup {
  const EngineDiagnosticsGroup(this.title, this.rows);

  final String title;
  final List<EngineDiagnosticsRow> rows;
}

abstract final class EngineDiagnosticsRows {
  static const unavailable = 'indisponível';

  static List<EngineDiagnosticsGroup> from(
    EngineDiagnosticsSnapshot snapshot, {
    String? operatingSystem,
  }) {
    final system = operatingSystem ?? _currentSystem();
    final sample = snapshot.sample;
    final flags = snapshot.flags;
    return [
      EngineDiagnosticsGroup('Motor', [
        EngineDiagnosticsRow('Motor solicitado', _mode(snapshot.requestedMode)),
        EngineDiagnosticsRow('Motor efetivo', switch (snapshot.effectiveMode) {
          MetricKnown<EngineMode>(:final value) => _mode(value),
          _ => unavailable,
        }),
        EngineDiagnosticsRow(
          'Motivo do retorno ao legado',
          _fallback(snapshot),
        ),
      ]),
      EngineDiagnosticsGroup('Vídeo', [
        EngineDiagnosticsRow('Decodificador', _text(sample.decoder)),
        EngineDiagnosticsRow('Renderizador', _text(sample.renderer)),
        EngineDiagnosticsRow(
          'FPS nominal',
          _number(sample.fpsNominal, suffix: ' fps'),
        ),
        EngineDiagnosticsRow(
          'FPS observado',
          _number(sample.fpsObserved, suffix: ' fps'),
        ),
      ]),
      EngineDiagnosticsGroup('Pressão', [
        EngineDiagnosticsRow('Câmeras abertas', _count(sample.sessions)),
        EngineDiagnosticsRow('Reconectando', _count(sample.reconnecting)),
        EngineDiagnosticsRow('Quadros perdidos', _count(sample.droppedFrames)),
        EngineDiagnosticsRow(
          'Aberturas em andamento',
          _count(sample.openingConnections),
        ),
        EngineDiagnosticsRow('Aberturas na fila', _count(sample.queuedOpens)),
        EngineDiagnosticsRow('Adaptação', _text(sample.adaptation)),
      ]),
      EngineDiagnosticsGroup('Ajustes ativos', [
        EngineDiagnosticsRow('Teto de aberturas', _enabled(flags.openCap)),
        EngineDiagnosticsRow(
          'Miniaturas adiadas',
          _enabled(flags.deferThumbnails),
        ),
        EngineDiagnosticsRow(
          'Textura por célula',
          flags.sizesTexturesOn(system)
              ? (flags.texture == TextureMode.cell
                    ? 'ativa'
                    : 'ajustada pela plataforma')
              : 'não se aplica nesta plataforma',
        ),
        EngineDiagnosticsRow(
          'Fila de vídeo no Windows',
          system != 'windows'
              ? 'não se aplica nesta plataforma'
              : flags.windowsQueue == WindowsQueueMode.latest
              ? 'só o quadro mais recente'
              : 'fila padrão',
        ),
        EngineDiagnosticsRow('Adaptação automática', _adaptiveStatus(snapshot)),
      ]),
    ];
  }

  static String _currentSystem() {
    if (kIsWeb) return 'web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      TargetPlatform.macOS => 'macos',
      TargetPlatform.fuchsia => 'fuchsia',
    };
  }

  static String _mode(EngineMode mode) => switch (mode) {
    EngineMode.legacy => 'Legado',
    EngineMode.shadow => 'Sombra (apenas observa)',
    EngineMode.rust => 'Rust',
  };

  static String _enabled(bool value) => value ? 'ativo' : 'desativado';

  static String _adaptiveStatus(EngineDiagnosticsSnapshot snapshot) {
    final effective = snapshot.effectiveMode;
    if (effective is! MetricKnown<EngineMode>) {
      return snapshot.flags.adaptive ? unavailable : _enabled(false);
    }
    if (effective.value != EngineMode.rust) return _enabled(false);
    if (!snapshot.live && !snapshot.flags.adaptive) return _enabled(false);
    final engine = snapshot.sample.engine;
    if (engine != null) return _enabled(engine.adaptiveEnabled);
    final adaptation = snapshot.sample.adaptation;
    if (adaptation is MetricKnown<String> &&
        (adaptation.value == 'Desligada pelo operador' ||
            adaptation.value == 'Desativada')) {
      return _enabled(false);
    }
    return _enabled(snapshot.flags.adaptive);
  }

  static String _text(MetricValue<String> value) => switch (value) {
    MetricKnown<String>(:final value) => value,
    _ => unavailable,
  };

  static String _count(MetricValue<int> value) => switch (value) {
    MetricKnown<int>(:final value) => '$value',
    _ => unavailable,
  };

  static String _number(MetricValue<double> value, {required String suffix}) =>
      switch (value) {
        MetricKnown<double>(:final value) =>
          '${value.toStringAsFixed(1)}$suffix',
        _ => unavailable,
      };

  static String _fallback(EngineDiagnosticsSnapshot snapshot) {
    final reason = snapshot.fallbackReason;
    if (reason != null) return _reason(reason);
    return switch (snapshot.effectiveMode) {
      MetricKnown<EngineMode>(:final value)
          when value == snapshot.requestedMode =>
        'nenhum',
      MetricKnown<EngineMode>() => 'motivo não informado',
      _ => unavailable,
    };
  }

  static String _reason(EngineFallbackReason reason) => switch (reason) {
    EngineFallbackReason.unsupportedPlatform => 'plataforma sem suporte',
    EngineFallbackReason.libraryMissing => 'biblioteca do motor ausente',
    EngineFallbackReason.abiMismatch => 'biblioteca incompatível com o app',
    EngineFallbackReason.createFailed => 'falha ao iniciar o motor',
    EngineFallbackReason.stepFailed => 'falha durante a execução',
    EngineFallbackReason.invalidResponse => 'resposta inválida do motor',
    EngineFallbackReason.staleResponse => 'resposta fora de época',
    EngineFallbackReason.timeout => 'tempo esgotado',
    EngineFallbackReason.isolateLost => 'processo do motor encerrado',
    EngineFallbackReason.queueOverflow => 'fila do motor saturada',
    EngineFallbackReason.batchTooLarge => 'lote de eventos grande demais',
  };
}
