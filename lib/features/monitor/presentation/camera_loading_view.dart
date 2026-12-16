import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../application/rtsp_session.dart';

class CameraLoadingView extends StatelessWidget {
  const CameraLoadingView({
    required this.status,
    this.error,
    this.simpleMode = false,
    this.retryDelay,
    this.onRetry,
    super.key,
  });

  final CameraPlaybackStatus status;
  final String? error;
  final bool simpleMode;
  final Duration? retryDelay;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final title = switch (status) {
      CameraPlaybackStatus.idle => 'Preparando câmera',
      CameraPlaybackStatus.connecting => 'Conectando à câmera',
      CameraPlaybackStatus.playing => 'Aguardando vídeo',
      CameraPlaybackStatus.reconnecting => 'Reconectando à câmera',
      CameraPlaybackStatus.error => 'Câmera indisponível',
      CameraPlaybackStatus.paused => 'Câmera pausada',
    };
    final explanation = simpleMode && error != null
        ? 'Não foi possível ver a imagem. Confira a rede, o endereço, o usuário e a senha da câmera.'
        : switch (status) {
            CameraPlaybackStatus.reconnecting when error != null => error!,
            CameraPlaybackStatus.reconnecting =>
              'Nova tentativa automática em breve',
            CameraPlaybackStatus.error when error != null => error!,
            CameraPlaybackStatus.error => 'Confira a rede e os dados da câmera',
            CameraPlaybackStatus.connecting => 'Aguardando o primeiro quadro',
            _ => '',
          };
    final secondary =
        retryDelay == null || status != CameraPlaybackStatus.reconnecting
        ? explanation
        : '$explanation · Nova tentativa em ${retryDelay!.inSeconds} s';
    final waiting =
        status == CameraPlaybackStatus.idle ||
        status == CameraPlaybackStatus.connecting ||
        status == CameraPlaybackStatus.playing ||
        status == CameraPlaybackStatus.reconnecting;
    if (waiting) {
      return ColoredBox(
        color: const Color(0xFF0D1725),
        child: Center(
          child: Semantics(
            liveRegion: true,
            label: title,
            child: MediaQuery.disableAnimationsOf(context)
                ? const Icon(
                    Icons.videocam_outlined,
                    size: 24,
                    color: Color(0xFF8FB7FF),
                  )
                : const CameraLoadingSpinner(),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxHeight < 145 || constraints.maxWidth < 220;
        final tiny = constraints.maxHeight < 90;
        return ColoredBox(
          color: const Color(0xFF0D1725),
          child: Center(
            child: Padding(
              padding: EdgeInsets.all(tiny ? 4 : 12),
              child: Semantics(
                liveRegion: true,
                label: secondary.isEmpty ? title : '$title. $secondary',
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!tiny && status != CameraPlaybackStatus.error)
                      const Icon(
                        Icons.videocam_outlined,
                        size: 24,
                        color: Color(0xFF8FB7FF),
                      ),
                    if (!tiny || status != CameraPlaybackStatus.error) ...[
                      if (!tiny) const SizedBox(height: 8),
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (!compact && secondary.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        secondary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFFB9C7D9),
                          fontSize: 11,
                        ),
                      ),
                    ],
                    if (status == CameraPlaybackStatus.error &&
                        onRetry != null) ...[
                      if (!tiny) const SizedBox(height: 6),
                      if (tiny)
                        IconButton(
                          onPressed: onRetry,
                          tooltip: 'Tentar novamente',
                          icon: const Icon(Icons.refresh),
                        )
                      else if (compact)
                        TextButton(
                          onPressed: onRetry,
                          child: const Text('Tentar novamente'),
                        )
                      else
                        TextButton.icon(
                          onPressed: onRetry,
                          icon: const Icon(Icons.refresh, size: 17),
                          label: const Text('Tentar novamente'),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SharedSpinnerClock {
  static const int steps = 12;
  static const Duration interval = Duration(milliseconds: 150);

  static final ValueNotifier<int> tick = ValueNotifier<int>(0);
  static Timer? _timer;
  static int _subscribers = 0;

  static int get subscribers => _subscribers;
  static bool get isRunning => _timer?.isActive ?? false;

  static void acquire() {
    _subscribers++;
    if (_subscribers == 1) {
      _timer = Timer.periodic(interval, (_) {
        tick.value = (tick.value + 1) % steps;
      });
    }
  }

  static void release() {
    if (_subscribers <= 0) return;
    _subscribers--;
    if (_subscribers == 0) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

class CameraLoadingSpinner extends StatefulWidget {
  const CameraLoadingSpinner({super.key});

  @visibleForTesting
  static int get activeSubscribers => _SharedSpinnerClock.subscribers;

  @visibleForTesting
  static bool get hasActiveClock => _SharedSpinnerClock.isRunning;

  @override
  State<CameraLoadingSpinner> createState() => _CameraLoadingSpinnerState();
}

class _CameraLoadingSpinnerState extends State<CameraLoadingSpinner> {
  bool _subscribed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.of(context);
    if (enabled && !_subscribed) {
      _subscribed = true;
      _SharedSpinnerClock.acquire();
    } else if (!enabled && _subscribed) {
      _subscribed = false;
      _SharedSpinnerClock.release();
    }
  }

  @override
  void dispose() {
    if (_subscribed) {
      _subscribed = false;
      _SharedSpinnerClock.release();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: SizedBox.square(
      dimension: 28,
      child: _subscribed
          ? ValueListenableBuilder<int>(
              valueListenable: _SharedSpinnerClock.tick,
              builder: (context, step, _) => CustomPaint(
                painter: _SpinnerPainter(
                  step * 2 * math.pi / _SharedSpinnerClock.steps,
                ),
              ),
            )
          : const CustomPaint(painter: _SpinnerPainter(0)),
    ),
  );
}

class _SpinnerPainter extends CustomPainter {
  const _SpinnerPainter(this.angle);

  final double angle;

  static final Paint _trackPaint = Paint()
    ..color = const Color(0x338FB7FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.5;

  static final Paint _arcPaint = Paint()
    ..color = const Color(0xFF8FB7FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.5
    ..strokeCap = StrokeCap.round;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(2);
    canvas.drawArc(rect, 0, math.pi * 2, false, _trackPaint);
    canvas.drawArc(rect, angle, math.pi * 1.35, false, _arcPaint);
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) => old.angle != angle;
}
