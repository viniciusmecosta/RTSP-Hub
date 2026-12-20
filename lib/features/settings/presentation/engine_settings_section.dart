import 'package:material_ui/material_ui.dart';

import '../../../shared/infrastructure/preferences/engine_recovery_preference.dart';
import '../../monitor/application/engine/engine_flags.dart';
import '../application/engine_diagnostics_source.dart';
import 'engine_adaptive_tile.dart';
import 'engine_diagnostics_panel.dart';
import 'engine_recovery_tile.dart';

class EngineSettingsSection extends StatelessWidget {
  const EngineSettingsSection({
    required this.advanced,
    this.diagnostics,
    this.recovery,
    this.flags,
    super.key,
  });

  final bool advanced;
  final EngineDiagnosticsSource? diagnostics;
  final EngineRecovery? recovery;
  final EngineFlags? flags;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        advanced ? 'Motor de vídeo' : 'Recuperação',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 12),
      if (advanced) ...[
        EngineDiagnosticsPanel(source: diagnostics, recovery: recovery),
        const SizedBox(height: 12),
        EngineAdaptiveTile(recovery: recovery, flags: flags),
        const SizedBox(height: 12),
      ],
      EngineRecoveryTile(recovery: recovery),
      const SizedBox(height: 16),
    ],
  );
}
