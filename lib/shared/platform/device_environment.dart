import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class DeviceEnvironment {
  const DeviceEnvironment({
    this.isTelevision = false,
    this.isHomeActivity = false,
  });

  static const channel = MethodChannel('com.rtsp.rtsp_hub/device');
  final bool isTelevision;

  /// Verdadeiro quando o app foi aberto como tela inicial do aparelho.
  final bool isHomeActivity;

  static Future<DeviceEnvironment> load() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const DeviceEnvironment();
    }
    try {
      final values = await Future.wait([
        channel.invokeMethod<bool>('isTelevision'),
        channel.invokeMethod<bool>('isHomeActivity'),
      ]).timeout(const Duration(seconds: 1));
      return DeviceEnvironment(
        isTelevision: values[0] == true,
        isHomeActivity: values[1] == true,
      );
    } on Object {
      return const DeviceEnvironment();
    }
  }

  /// Se o app está habilitado como tela inicial (Android).
  static Future<bool> isHomeLauncherEnabled() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await channel.invokeMethod<bool>('isHomeLauncher') == true;
    } on Object {
      return false;
    }
  }

  /// Abre as configurações do sistema Android.
  static Future<bool> openSystemSettings() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await channel.invokeMethod<bool>('openSystemSettings') == true;
    } on Object {
      return false;
    }
  }

  /// Liga ou desliga o alias de tela inicial (Android).
  static Future<bool> setHomeLauncherEnabled(bool enabled) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await channel.invokeMethod<bool>('setHomeLauncher', enabled) ==
          true;
    } on Object {
      return false;
    }
  }
}

class DeviceEnvironmentScope extends InheritedWidget {
  const DeviceEnvironmentScope({
    required this.environment,
    required super.child,
    super.key,
  });

  final DeviceEnvironment environment;

  static DeviceEnvironment of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<DeviceEnvironmentScope>()
          ?.environment ??
      const DeviceEnvironment();

  @override
  bool updateShouldNotify(DeviceEnvironmentScope oldWidget) =>
      environment.isTelevision != oldWidget.environment.isTelevision ||
      environment.isHomeActivity != oldWidget.environment.isHomeActivity;
}
