import 'package:material_ui/material_ui.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';

class EngineRecoveryTile extends StatelessWidget {
  const EngineRecoveryTile({this.recovery, super.key});

  final EngineRecovery? recovery;

  @override
  Widget build(BuildContext context) {
    final state = recovery ?? EngineRecovery.instance;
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
          onChanged: (value) async {
            final saved = await state.request(value);
            if (!saved && context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Não foi possível salvar esta preferência.'),
                ),
              );
            }
          },
        ),
      ),
    );
  }
}
