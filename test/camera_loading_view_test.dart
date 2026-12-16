import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/camera_loading_view.dart';

void main() {
  Widget app({
    required CameraPlaybackStatus status,
    String? error,
    Duration? retryDelay,
    VoidCallback? onRetry,
    Size size = const Size(180, 110),
  }) => MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: size.width,
          height: size.height,
          child: CameraLoadingView(
            status: status,
            error: error,
            retryDelay: retryDelay,
            onRetry: onRetry,
          ),
        ),
      ),
    ),
  );

  testWidgets('mostra carregamento compacto sem estouro', (tester) async {
    await tester.pumpWidget(app(status: CameraPlaybackStatus.connecting));

    expect(find.byType(CameraLoadingSpinner), findsOneWidget);
    expect(find.text('Conectando à câmera'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mostra só o indicador ao reconectar', (tester) async {
    await tester.pumpWidget(
      app(
        status: CameraPlaybackStatus.reconnecting,
        error: 'A câmera não respondeu.',
        retryDelay: const Duration(seconds: 4),
        size: const Size(300, 180),
      ),
    );

    expect(find.byType(CameraLoadingSpinner), findsOneWidget);
    expect(find.text('Reconectando à câmera'), findsNothing);
    expect(find.textContaining('Nova tentativa'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('permite tentar novamente em câmera pequena', (tester) async {
    var retried = false;
    await tester.pumpWidget(
      app(
        status: CameraPlaybackStatus.error,
        error: 'Credenciais inválidas.',
        onRetry: () => retried = true,
        size: const Size(140, 75),
      ),
    );

    await tester.tap(find.byIcon(Icons.refresh));
    expect(retried, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compartilha um unico relogio e pausa com TickerMode desligado', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: 100,
                height: 80,
                child: CameraLoadingView(
                  status: CameraPlaybackStatus.connecting,
                ),
              ),
              SizedBox(
                width: 100,
                height: 80,
                child: CameraLoadingView(
                  status: CameraPlaybackStatus.reconnecting,
                ),
              ),
              TickerMode(
                enabled: false,
                child: SizedBox(
                  width: 100,
                  height: 80,
                  child: CameraLoadingView(
                    status: CameraPlaybackStatus.connecting,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    expect(CameraLoadingSpinner.activeSubscribers, 2);
    expect(CameraLoadingSpinner.hasActiveClock, isTrue);

    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    expect(CameraLoadingSpinner.activeSubscribers, 0);
    expect(CameraLoadingSpinner.hasActiveClock, isFalse);
  });
}
