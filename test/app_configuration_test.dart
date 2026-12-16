import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';

void main() {
  test('simple mode defaults safely and survives export and copy', () {
    expect(const AppConfiguration().simpleMode, isTrue);
    final advanced = const AppConfiguration().copyWith(simpleMode: false);
    expect(AppConfiguration.fromJson(advanced.toJson()).simpleMode, isFalse);
    expect(advanced.copyWith(bufferMs: 500).simpleMode, isFalse);
    expect(AppConfiguration.fromJson({}).simpleMode, isTrue);
  });

  test('migrates legacy resource mode and restores the last used screen', () {
    final configuration = AppConfiguration.fromJson({
      'settings': {
        'resourceMode': 'eco',
        'startupSection': 'last',
        'lastSection': 'monitor',
        'lastMonitorPage': 3,
      },
    });

    expect(configuration.resourceMode, 'light');
    expect(configuration.startupSection, 'last');
    expect(configuration.lastSection, 'monitor');
    expect(configuration.lastMonitorPage, 3);
  });

  test('clamps corrupt last monitor page values', () {
    final configuration = AppConfiguration.fromJson({
      'settings': {'lastMonitorPage': 999},
    });

    expect(configuration.lastMonitorPage, 3);
  });

  test('monitor label mode defaults to name and validates stored values', () {
    expect(const AppConfiguration().monitorLabelMode, 'name');
    final ip = const AppConfiguration().copyWith(monitorLabelMode: 'ip');
    expect(AppConfiguration.fromJson(ip.toJson()).monitorLabelMode, 'ip');
    expect(
      AppConfiguration.fromJson({
        'settings': {'monitorLabelMode': 'none'},
      }).monitorLabelMode,
      'none',
    );
    expect(
      AppConfiguration.fromJson({
        'settings': {'monitorLabelMode': 'corrupt'},
      }).monitorLabelMode,
      'name',
    );
  });
}
