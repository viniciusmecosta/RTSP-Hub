import 'package:material_ui/material_ui.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../../monitor/application/engine/engine_flags.dart';

class EngineAdaptiveTile extends StatefulWidget {
  const EngineAdaptiveTile({this.recovery, this.flags, super.key});

  final EngineRecovery? recovery;
  final EngineFlags? flags;

  @override
  State<EngineAdaptiveTile> createState() => _EngineAdaptiveTileState();
}

class _EngineAdaptiveTileState extends State<EngineAdaptiveTile> {
  bool _saving = false;

  Future<void> _toggle(EngineRecovery state, bool value) async {
    if (_saving) return;
    setState(() => _saving = true);
    final bool saved;
    try {
      saved = await state.requestAdaptive(value);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!saved && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Não foi possível salvar esta preferência.'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.recovery ?? EngineRecovery.instance;
    final baseFlags = widget.flags ?? EngineFlags.current;
    final emergencyLegacy = state.appliedAtLaunch;
    final rustEngine = baseFlags.engine == EngineMode.rust && !emergencyLegacy;
    return Card(
      child: ValueListenableBuilder<bool?>(
        valueListenable: state.adaptiveOverride,
        builder: (context, override, _) {
          final value = rustEngine ? (override ?? baseFlags.adaptive) : false;
          final subtitle = emergencyLegacy
              ? 'Indisponível no modo legado de emergência. Desative "Voltar ao motor legado" e reinicie o RTSP Hub para usar a adaptação automática.'
              : !rustEngine
              ? 'Disponível apenas quando o motor Rust está ativo.'
              : 'Ajusta gradualmente miniaturas, superfícies ocultas e qualidade sob pressão do dispositivo. Fica só neste aparelho, fora de backups e perfis.';
          return SwitchListTile(
            secondary: const Icon(Icons.tune_outlined),
            title: const Text('Adaptação automática'),
            subtitle: Text(subtitle),
            value: value,
            onChanged: (!rustEngine || _saving)
                ? null
                : (next) => _toggle(state, next),
          );
        },
      ),
    );
  }
}
