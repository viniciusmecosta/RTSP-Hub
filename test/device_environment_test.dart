import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/shared/platform/device_environment.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeviceEnvironment.channel, null);
  });

  for (final television in [true, false]) {
    test(
      'Android reports television=$television independently of size',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(DeviceEnvironment.channel, (call) async {
              if (call.method == 'isTelevision') return television;
              if (call.method == 'isHomeActivity') return false;
              fail('unexpected method ${call.method}');
            });
        expect((await DeviceEnvironment.load()).isTelevision, television);
      },
    );
  }

  test('Android reports when launched as home activity', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeviceEnvironment.channel, (call) async {
          return call.method == 'isHomeActivity';
        });
    final environment = await DeviceEnvironment.load();
    expect(environment.isTelevision, isFalse);
    expect(environment.isHomeActivity, isTrue);
  });

  test('home launcher toggle talks to the device channel on Android', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeviceEnvironment.channel, (call) async {
          calls.add(call);
          if (call.method == 'setHomeLauncher') return call.arguments == true;
          return true;
        });
    expect(await DeviceEnvironment.isHomeLauncherEnabled(), isTrue);
    expect(await DeviceEnvironment.setHomeLauncherEnabled(true), isTrue);
    expect(await DeviceEnvironment.setHomeLauncherEnabled(false), isFalse);
    expect(calls.map((call) => call.method), [
      'isHomeLauncher',
      'setHomeLauncher',
      'setHomeLauncher',
    ]);
  });

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    test('$platform uses the native layout without an Android call', () async {
      debugDefaultTargetPlatformOverride = platform;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            DeviceEnvironment.channel,
            (_) async => throw StateError('must not call'),
          );
      expect((await DeviceEnvironment.load()).isTelevision, isFalse);
    });
  }

  test('older native build fails safely without TV detection', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          DeviceEnvironment.channel,
          (_) async => throw MissingPluginException(),
        );
    expect((await DeviceEnvironment.load()).isTelevision, isFalse);
  });
}
