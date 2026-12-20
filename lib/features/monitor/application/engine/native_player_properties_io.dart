import 'package:media_kit/media_kit.dart';

bool isNativePlayerBackend(PlatformPlayer? backend) => backend is NativePlayer;

Future<void> setNativePlayerProperty(
  PlatformPlayer backend,
  String name,
  String value, {
  bool waitForInitialization = true,
}) => (backend as NativePlayer).setProperty(
  name,
  value,
  waitForInitialization: waitForInitialization,
);

Future<String> getNativePlayerProperty(PlatformPlayer backend, String name) =>
    (backend as NativePlayer).getProperty(name);
