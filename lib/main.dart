import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app.dart';
import 'features/monitor/application/engine/engine_flags.dart';
import 'shared/design_system/app_logo.dart';
import 'shared/design_system/app_theme.dart';
import 'shared/infrastructure/preferences/engine_recovery_preference.dart';
import 'shared/infrastructure/single_instance/single_instance_guard.dart';
import 'shared/platform/linux_startup_service.dart';
import 'shared/platform/device_environment.dart';
import 'shared/platform/windows_startup_service.dart';
import 'features/monitor/application/rtsp_session.dart';

export 'app/app.dart' show MyApp, RtspHubApp, RtspViewApp;

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final recovery = await EngineRecovery.load();
  if (recovery.appliedAtLaunch) {
    EngineFlags.current = EngineFlags.emergencyLegacy;
  } else if (recovery.adaptiveAtLaunch case final adaptive?) {
    EngineFlags.current = EngineFlags.current.copyWith(adaptive: adaptive);
  }
  final desktop =
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
  SingleInstanceGuard? guard;
  if (desktop) {
    final supportDirFuture = getApplicationSupportDirectory();
    final windowInitFuture = windowManager.ensureInitialized();
    try {
      guard = await SingleInstanceGuard.acquire(
        baseDirectory: await supportDirFuture,
      );
    } on Object {
      runApp(
        const _StartupNoticeApp(
          message:
              'Não foi possível reservar o acesso exclusivo. Confira as permissões da pasta de dados do RTSP Hub.',
        ),
      );
      return;
    }
    if (guard == null) {
      runApp(
        const _StartupNoticeApp(
          message: 'O RTSP Hub já está aberto nesta sessão.',
        ),
      );
      return;
    }
    await windowInitFuture;
    if (Platform.isLinux) {
      unawaited(LinuxStartupService().isEnabled());
    } else if (Platform.isWindows) {
      unawaited(WindowsStartupService().isEnabled());
    }
    unawaited(
      windowManager.waitUntilReadyToShow(
        const WindowOptions(
          size: Size(1280, 800),
          minimumSize: Size(640, 480),
          center: true,
          title: 'RTSP Hub',
        ),
        () async {
          await windowManager.show();
          await windowManager.focus();
        },
      ),
    );
  }
  final deviceEnvironment = await DeviceEnvironment.load();
  RtspSession.televisionDevice = deviceEnvironment.isTelevision;
  runApp(
    RtspHubApp(
      deviceEnvironment: deviceEnvironment,
      forceConfiguration:
          arguments.contains('--config') || arguments.contains('-c'),
      desktopWindowManager: desktop,
      instanceGuard: guard,
    ),
  );
}

class _StartupNoticeApp extends StatelessWidget {
  const _StartupNoticeApp({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RTSP Hub',
    theme: AppTheme.light,
    darkTheme: AppTheme.dark,
    home: Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AppLogo(size: 64, semanticLabel: 'RTSP Hub'),
              const SizedBox(height: 12),
              Text(message),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => exit(0),
                child: const Text('Fechar'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
