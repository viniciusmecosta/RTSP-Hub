import 'package:media_kit/media_kit.dart';

bool isNativePlayerBackend(PlatformPlayer? backend) => false;

Future<void> setNativePlayerProperty(
  PlatformPlayer backend,
  String name,
  String value, {
  bool waitForInitialization = true,
}) => Future.value();

Future<String> getNativePlayerProperty(PlatformPlayer backend, String name) =>
    Future.value('');
