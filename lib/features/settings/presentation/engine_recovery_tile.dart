import 'package:material_ui/material_ui.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';

class EngineRecoveryTile extends StatefulWidget {
  const EngineRecoveryTile({this.recovery, super.key});

  final EngineRecovery? recovery;

  @override
  State<EngineRecoveryTile> createState() => _EngineRecoveryTileState();
}

class _EngineRecoveryTileState extends State<EngineRecoveryTile> {
  bool _saving = false;

  Future<void> _toggle(EngineRecovery state, bool value) async {
    if (_saving) return;
    setState(() => _saving = true);
    final bool saved;
    try {
      saved = await state.request(value);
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
    return Card(
      child: ValueListenableBuilder<bool>(
        valueListenable: state.requested,
        builder: (context, requested, _) => SwitchListTile(
          secondary: const Icon(Icons.restore_outlined),
          title: const Text('Voltar ao motor legado'),
          subtitle: Text(
            [
              'Recurso de emergência. Desliga o motor Rust e as melhorias (textura por célula, fila no Windows, teto de aberturas, miniaturas adiadas e adaptação) na próxima abertura do aplicativo. Fica só neste aparelho, fora de backups e perfis.',
              if (state.restartPending) 'Reinicie o RTSP Hub para aplicar.',
            ].join(' '),
          ),
          value: requested,
          onChanged: _saving ? null : (value) => _toggle(state, value),
        ),
      ),
    );
  }
}
