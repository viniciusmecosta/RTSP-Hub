import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/presentation/camera_loading_view.dart';
import 'package:rtsp_hub/shared/design_system/app_theme.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/widgets/monitor_camera_tile.dart';

void main() {
  testWidgets(
    'a camera sem controller mostra a reconexao mesmo apos um quadro anterior',
    (tester) async {
      const camera = CameraDevice(
        id: 'front',
        name: 'Entrada principal e acesso lateral da garagem',
        host: '192.168.1.10',
        mainPath: '/main',
      );
      final session = RtspSession(
        camera: camera,
        password: null,
        defaultPort: 554,
        bufferMs: 300,
        useMainStream: false,
      );
      addTearDown(session.disposeSession);
      session.firstFrameRendered.value = true;
      session.status.value = CameraPlaybackStatus.reconnecting;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 160,
                height: 110,
                child: MonitorCameraTile(
                  camera: camera,
                  session: session,
                  onTap: _noop,
                  onFocus: _noop,
                  onRetry: null,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();

      expect(find.byType(CameraLoadingSpinner), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('monitor identifies the channel selected for a camera', (
    tester,
  ) async {
    const camera = CameraDevice(
      id: 'front',
      name: 'Entrada',
      host: '192.168.1.10',
      mainPath: '/main',
      savedPaths: ['/main', '/channel-2'],
      selectedPath: '/channel-2',
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 480,
            height: 270,
            child: MonitorCameraTile(
              camera: camera,
              session: null,
              onTap: _noop,
              onFocus: _noop,
              onRetry: null,
            ),
          ),
        ),
      ),
    );

    expect(find.text('Entrada (/channel-2)'), findsOneWidget);
    expect(find.text('Entrada (/main)'), findsNothing);
    expect(find.byIcon(Icons.more_vert), findsNothing);
    expect(find.byTooltip('Opções da câmera'), findsNothing);
  });

  for (final mode in ['ip', 'none']) {
    testWidgets('monitor label mode $mode controls the overlay', (
      tester,
    ) async {
      const camera = CameraDevice(
        id: 'front',
        name: 'Entrada',
        host: '192.168.1.10',
        mainPath: '/main',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 480,
              height: 270,
              child: MonitorCameraTile(
                camera: camera,
                session: null,
                labelMode: mode,
                onTap: _noop,
                onFocus: _noop,
                onRetry: null,
              ),
            ),
          ),
        ),
      );

      if (mode == 'ip') {
        expect(find.text('192.168.1.10'), findsOneWidget);
        expect(find.text('Entrada'), findsNothing);
      } else {
        expect(find.text('Entrada'), findsNothing);
        expect(find.text('192.168.1.10'), findsNothing);
      }
    });
  }
  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets('channel menu uses theme contrast in ${theme.brightness}', (
      tester,
    ) async {
      const camera = CameraDevice(
        id: 'a',
        name: 'Entrada',
        host: '10.0.0.2',
        mainPath: '/main',
        savedPaths: ['/main', '/other'],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(
            body: SizedBox(
              width: 480,
              height: 270,
              child: MonitorCameraTile(
                camera: camera,
                session: null,
                showMenu: true,
                onTap: _noop,
                onFocus: _noop,
                onRetry: null,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('Opções da câmera'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      final icon = tester.widget<Icon>(
        find.byIcon(Icons.radio_button_unchecked),
      );
      expect(icon.color, theme.colorScheme.onSurfaceVariant);
      final foreground = icon.color!.computeLuminance();
      final background = theme.colorScheme.surfaceContainer.computeLuminance();
      final lighter = foreground > background ? foreground : background;
      final darker = foreground > background ? background : foreground;
      expect((lighter + 0.05) / (darker + 0.05), greaterThanOrEqualTo(3));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'encaminha resize para onRenderBoxChanged quando fornecido e preserva updateRenderBox sem callback',
    (tester) async {
      const camera = CameraDevice(
        id: 'cam-resize',
        name: 'Entrada',
        host: '192.0.2.20',
        mainPath: '/main',
      );
      final controller = _FakeVideoController();
      final session = _ResizeTrackingSession(
        camera: camera,
        controller: controller,
      );
      addTearDown(() async {
        await session.disposeSession();
        controller.dispose();
      });
      final reported = <Size>[];

      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 180,
              child: MonitorCameraTile(
                camera: camera,
                session: session,
                slotIndex: 2,
                onRenderBoxChanged: reported.add,
                onTap: _noop,
                onRetry: null,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(reported, [const Size(320, 180)]);
      expect(session.boxes, isEmpty);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 480,
              height: 270,
              child: MonitorCameraTile(
                camera: camera,
                session: session,
                onTap: _noop,
                onRetry: null,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(session.boxes, [const Size(480, 270)]);
    },
  );
}

class _FakePlayerStream extends Fake implements PlayerStream {
  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<int?> get width => const Stream.empty();
  @override
  Stream<int?> get height => const Stream.empty();
  @override
  Stream<List<String>> get subtitle => const Stream.empty();
}

class _FakePlayer extends Fake implements Player {
  @override
  PlatformPlayer? platform;
  @override
  final PlayerStream stream = _FakePlayerStream();
  @override
  final PlayerState state = const PlayerState();
}

class _FakeVideoController extends Fake implements VideoController {
  @override
  final Player player = _FakePlayer();
  @override
  final ValueNotifier<PlatformVideoController?> notifier = ValueNotifier(null);
  @override
  final ValueNotifier<Rect?> rect = ValueNotifier(
    const Rect.fromLTWH(0, 0, 1280, 720),
  );

  void dispose() {
    notifier.dispose();
    rect.dispose();
  }
}

class _ResizeTrackingSession extends RtspSession {
  _ResizeTrackingSession({required super.camera, required this.controller})
    : super(
        password: null,
        defaultPort: 554,
        bufferMs: 300,
        useMainStream: false,
      );

  final VideoController controller;
  final List<Size> boxes = [];

  @override
  VideoController? get videoController => controller;

  @override
  void updateRenderBox(Size physicalSize) {
    boxes.add(physicalSize);
  }
}

void _noop() {}
