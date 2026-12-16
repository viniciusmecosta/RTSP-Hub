import '../../features/camera_catalog/domain/camera_device.dart';
import '../../features/layouts/domain/freeform_slot.dart';
import '../../features/layouts/domain/saved_monitor_profile.dart';
import '../../features/settings/domain/performance_preset.dart';
import '../../features/monitor/domain/monitor_paging_policy.dart';

class AppConfiguration {
  const AppConfiguration({
    this.schemaVersion = 1,
    this.simpleMode = true,
    this.cameras = const [],
    this.monitorProfiles = const [],
    this.layoutId = 'GRID_4',
    this.slotCameraIds = const [null, null, null, null],
    this.freeformSlots = const [],
    this.defaultPort = 554,
    this.defaultUser = 'admin',
    this.defaultPath = '/Streaming/Channels/101',
    this.defaultSubPath = '',
    this.bufferMs = 300,
    this.resourceMode = 'light',
    this.themeMode = 'system',
    this.autoFullscreen = true,
    this.startupSection = 'auto',
    this.lastSection = 'dashboard',
    this.lastMonitorPage = 0,
    this.tutorialCompleted = false,
    this.lastProfileId,
    this.monitorPageSize = 0,
    this.videoFitMode = 'smart',
    this.defaultStreamMode = 'sub',
    this.monitorLabelMode = 'name',
  });

  final bool simpleMode;
  final int schemaVersion;
  final List<CameraDevice> cameras;
  final List<SavedMonitorProfile> monitorProfiles;
  final String layoutId;
  final List<String?> slotCameraIds;
  final List<FreeformSlot> freeformSlots;
  final int defaultPort;
  final String defaultUser;
  final String defaultPath;
  final String defaultSubPath;
  final int bufferMs;
  final String resourceMode;
  final String themeMode;
  final bool autoFullscreen;
  final String startupSection;
  final String lastSection;
  final int lastMonitorPage;
  final bool tutorialCompleted;
  final String? lastProfileId;
  final int monitorPageSize;
  final String videoFitMode;
  final String defaultStreamMode;
  final String monitorLabelMode;

  AppConfiguration copyWith({
    bool? simpleMode,
    List<CameraDevice>? cameras,
    List<SavedMonitorProfile>? monitorProfiles,
    String? layoutId,
    List<String?>? slotCameraIds,
    List<FreeformSlot>? freeformSlots,
    int? defaultPort,
    String? defaultUser,
    String? defaultPath,
    String? defaultSubPath,
    int? bufferMs,
    String? resourceMode,
    String? themeMode,
    bool? autoFullscreen,
    String? startupSection,
    String? lastSection,
    int? lastMonitorPage,
    bool? tutorialCompleted,
    String? lastProfileId,
    bool clearLastProfileId = false,
    int? monitorPageSize,
    String? videoFitMode,
    String? defaultStreamMode,
    String? monitorLabelMode,
  }) => AppConfiguration(
    schemaVersion: schemaVersion,
    simpleMode: simpleMode ?? this.simpleMode,
    cameras: cameras ?? this.cameras,
    monitorProfiles: monitorProfiles ?? this.monitorProfiles,
    layoutId: layoutId ?? this.layoutId,
    slotCameraIds: slotCameraIds ?? this.slotCameraIds,
    freeformSlots: freeformSlots ?? this.freeformSlots,
    defaultPort: defaultPort ?? this.defaultPort,
    defaultUser: defaultUser ?? this.defaultUser,
    defaultPath: defaultPath ?? this.defaultPath,
    defaultSubPath: defaultSubPath ?? this.defaultSubPath,
    bufferMs: bufferMs ?? this.bufferMs,
    resourceMode: resourceMode ?? this.resourceMode,
    themeMode: themeMode ?? this.themeMode,
    autoFullscreen: autoFullscreen ?? this.autoFullscreen,
    startupSection: startupSection ?? this.startupSection,
    lastSection: lastSection ?? this.lastSection,
    lastMonitorPage: lastMonitorPage ?? this.lastMonitorPage,
    tutorialCompleted: tutorialCompleted ?? this.tutorialCompleted,
    lastProfileId: clearLastProfileId
        ? null
        : lastProfileId ?? this.lastProfileId,
    monitorPageSize: monitorPageSize ?? this.monitorPageSize,
    videoFitMode: videoFitMode ?? this.videoFitMode,
    defaultStreamMode: defaultStreamMode ?? this.defaultStreamMode,
    monitorLabelMode: monitorLabelMode ?? this.monitorLabelMode,
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': schemaVersion,
    'savedAt': DateTime.now().toUtc().toIso8601String(),
    'settings': {
      'simpleMode': simpleMode,
      'defaultPort': defaultPort,
      'defaultUser': defaultUser,
      'defaultPath': defaultPath,
      'defaultSubPath': defaultSubPath,
      'bufferMs': bufferMs,
      'resourceMode': resourceMode,
      'themeMode': themeMode,
      'autoFullscreen': autoFullscreen,
      'startupSection': startupSection,
      'lastSection': lastSection,
      'lastMonitorPage': lastMonitorPage,
      'tutorialCompleted': tutorialCompleted,
      'lastProfileId': lastProfileId,
      'monitorPageSize': monitorPageSize,
      'videoFitMode': videoFitMode,
      'defaultStreamMode': defaultStreamMode,
      'monitorLabelMode': monitorLabelMode,
    },
    'cameras': cameras.map((camera) => camera.toJson()).toList(),
    'monitorProfiles': monitorProfiles
        .map((profile) => profile.toJson())
        .toList(),
    'layout': {
      'id': layoutId,
      'slots': slotCameraIds,
      'freeformSlots': freeformSlots.map((s) => s.toJson()).toList(),
    },
  };

  factory AppConfiguration.fromJson(Map<String, Object?> json) {
    final settings = Map<String, Object?>.from(
      json['settings'] as Map? ?? const {},
    );
    final layout = Map<String, Object?>.from(
      json['layout'] as Map? ?? const {},
    );
    final cameras = (json['cameras'] as List? ?? const [])
        .map(
          (item) =>
              CameraDevice.fromJson(Map<String, Object?>.from(item as Map)),
        )
        .toList(growable: false);
    final monitorProfiles = (json['monitorProfiles'] as List? ?? const [])
        .map(
          (item) => SavedMonitorProfile.fromJson(
            Map<String, Object?>.from(item as Map),
          ),
        )
        .toList(growable: false);
    final slots = (layout['slots'] as List? ?? const [])
        .map((item) => item as String?)
        .toList(growable: false);
    final rawFreeform = (layout['freeformSlots'] as List? ?? const []);
    final freeform = rawFreeform
        .map(
          (item) =>
              FreeformSlot.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList(growable: false);
    return AppConfiguration(
      simpleMode: settings['simpleMode'] as bool? ?? true,
      schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 1,
      cameras: cameras,
      monitorProfiles: monitorProfiles,
      layoutId: layout['id'] as String? ?? 'GRID_4',
      slotCameraIds: slots.isEmpty ? const [null, null, null, null] : slots,
      freeformSlots: freeform,
      defaultPort: (settings['defaultPort'] as num?)?.toInt() ?? 554,
      defaultUser: settings['defaultUser'] as String? ?? 'admin',
      defaultPath:
          settings['defaultPath'] as String? ?? '/Streaming/Channels/101',
      defaultSubPath: settings['defaultSubPath'] as String? ?? '',
      bufferMs: (settings['bufferMs'] as num?)?.toInt() ?? 300,
      resourceMode: PerformancePreset.fromId(
        settings['resourceMode'] as String?,
      ).id,
      themeMode: settings['themeMode'] as String? ?? 'system',
      autoFullscreen: settings['autoFullscreen'] as bool? ?? true,
      startupSection: switch (settings['startupSection']) {
        'auto' => 'auto',
        'dashboard' => 'dashboard',
        'monitor' ||
        'cameras' ||
        'layouts' => settings['startupSection'] as String,
        'settings' || 'last' => settings['startupSection'] as String,
        _ => 'auto',
      },
      lastSection: switch (settings['lastSection']) {
        'dashboard' ||
        'monitor' ||
        'cameras' ||
        'layouts' ||
        'settings' => settings['lastSection'] as String,
        _ => 'dashboard',
      },
      lastMonitorPage: ((settings['lastMonitorPage'] as num?)?.toInt() ?? 0)
          .clamp(0, slots.isEmpty ? 3 : slots.length - 1),
      tutorialCompleted: settings['tutorialCompleted'] as bool? ?? false,
      lastProfileId: settings['lastProfileId'] as String?,
      monitorPageSize: switch (settings['monitorPageSize']) {
        final int value when MonitorPagingPolicy.choices.contains(value) =>
          value,
        _ => 0,
      },
      videoFitMode: switch (settings['videoFitMode']) {
        'contain' => 'contain',
        'fill' => 'fill',
        _ => 'smart',
      },
      defaultStreamMode: switch (settings['defaultStreamMode']) {
        'main' => 'main',
        'auto' => 'auto',
        _ => 'sub',
      },
      monitorLabelMode: switch (settings['monitorLabelMode']) {
        'ip' => 'ip',
        'none' => 'none',
        _ => 'name',
      },
    );
  }
}
