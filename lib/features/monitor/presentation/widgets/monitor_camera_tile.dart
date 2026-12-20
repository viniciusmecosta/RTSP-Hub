import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../../camera_catalog/domain/camera_device.dart';
import '../../../layouts/domain/layout_geometry.dart';
import '../../application/rtsp_session.dart';
import '../camera_loading_view.dart';
import '../../../../shared/design_system/focusable_surface.dart';

class MonitorCameraTile extends StatelessWidget {
  const MonitorCameraTile({
    required this.camera,
    required this.session,
    required this.onTap,
    this.onFocus,
    this.onDoubleTap,
    this.onChoose,
    this.onClone,
    this.onSwitchChannel,
    this.slotIndex,
    this.onRenderBoxChanged,
    this.autofocus = false,
    this.fitMode = 'smart',
    this.labelMode = 'name',
    this.showMenu = false,
    this.simpleMode = false,
    required this.onRetry,
    super.key,
  });

  final CameraDevice? camera;
  final RtspSession? session;
  final VoidCallback onTap;
  final VoidCallback? onFocus;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onChoose;
  final VoidCallback? onClone;
  final ValueChanged<String>? onSwitchChannel;
  final int? slotIndex;
  final ValueChanged<Size>? onRenderBoxChanged;
  final VoidCallback? onRetry;
  final bool autofocus;
  final String fitMode;
  final String labelMode;
  final bool showMenu;
  final bool simpleMode;

  @override
  Widget build(BuildContext context) {
    final currentSession = session;
    if (currentSession == null) return _content(context);
    return ListenableBuilder(
      listenable: currentSession,
      builder: (context, _) => _content(context),
    );
  }

  double _videoAspectRatio() {
    final resolution = session?.currentResolution;
    if (resolution != null) {
      final parts = resolution.split(RegExp(r'[×xX]'));
      if (parts.length == 2) {
        final width = double.tryParse(parts[0].trim());
        final height = double.tryParse(parts[1].trim());
        if (width != null && height != null && width > 0 && height > 0) {
          return width / height;
        }
      }
    }
    return LayoutGeometry.cameraAspectRatio;
  }

  String _label() {
    final current = camera!;
    if (labelMode == 'ip') return current.host;
    return current.availableChannels.length > 1
        ? '${current.name} (${current.activeChannel?.label ?? ''})'
        : current.name;
  }

  Widget _buildVideoSurface(VideoController controller) {
    if (fitMode == 'contain') {
      return Video(
        controller: controller,
        fit: BoxFit.contain,
        fill: Colors.black,
        controls: NoVideoControls,
        wakelock: false,
      );
    }
    if (fitMode == 'fill') {
      return Video(
        controller: controller,
        fit: BoxFit.fill,
        fill: Colors.black,
        controls: NoVideoControls,
        wakelock: false,
      );
    }
    final targetAspectRatio = _videoAspectRatio();
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = LayoutGeometry.fittedVideoSize(
          constraints.biggest,
          fitMode: fitMode,
          targetAspectRatio: targetAspectRatio,
        );
        return ColoredBox(
          color: Colors.black,
          child: Center(
            child: SizedBox.fromSize(
              size: size,
              child: Video(
                controller: controller,
                fit: BoxFit.fill,
                fill: Colors.black,
                controls: NoVideoControls,
                wakelock: false,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _content(BuildContext context) {
    final current = session;
    final controller = current?.videoController;
    return ColoredBox(
      color: const Color(0xFF111821),
      child: Stack(
        fit: StackFit.expand,
        children: [
          FocusableSurface(
            autofocus: autofocus,
            label: camera == null ? 'Posição vazia' : 'Câmera ${camera!.name}',
            onActivate: onFocus,
            child: GestureDetector(
              onTap: onTap,
              onDoubleTap: onDoubleTap,
              onLongPress: onChoose,
              onSecondaryTap: onFocus,
              behavior: HitTestBehavior.opaque,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (controller != null)
                    _VideoLayout(
                      session: current!,
                      controller: controller,
                      slotIndex: slotIndex,
                      onRenderBoxChanged: onRenderBoxChanged,
                      child: _buildVideoSurface(controller),
                    )
                  else if (camera == null)
                    const Center(
                      child: Icon(
                        Icons.videocam_off_outlined,
                        size: 32,
                        color: Color(0xFF526174),
                      ),
                    )
                  else
                    const SizedBox.shrink(),
                  if (camera == null)
                    const Center(
                      child: Text(
                        'Posição vazia',
                        style: TextStyle(color: Color(0xFF8A98AA)),
                      ),
                    ),
                  if (camera != null &&
                      (session?.videoController == null ||
                          session?.firstFrameRendered.value != true))
                    Positioned.fill(
                      child: CameraLoadingView(
                        simpleMode: simpleMode,
                        status:
                            session?.status.value ?? CameraPlaybackStatus.idle,
                        error: session?.error.value,
                        retryDelay: session?.nextRetryDelay,
                        onRetry: onRetry,
                      ),
                    ),
                  if (camera != null && labelMode != 'none')
                    Positioned(
                      left: 8,
                      right: 8,
                      bottom: 8,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.58),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 4,
                            ),
                            child: Text(
                              _label(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (showMenu &&
              camera != null &&
              (camera!.availableChannels.length > 1 ||
                  onClone != null ||
                  onSwitchChannel != null))
            Positioned(
              top: 6,
              right: 6,
              child: Material(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(16),
                child: PopupMenuButton<String>(
                  tooltip: 'Opções da câmera',
                  icon: const Icon(
                    Icons.more_vert,
                    color: Colors.white,
                    size: 18,
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 140),
                  onSelected: (value) {
                    if (value == 'focus') {
                      (onFocus ?? onTap)();
                    } else if (value == 'clone') {
                      onClone?.call();
                    } else if (value.startsWith('channel:')) {
                      onSwitchChannel?.call(value.substring('channel:'.length));
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'focus',
                      child: Row(
                        children: const [
                          Icon(Icons.fullscreen, size: 18),
                          SizedBox(width: 8),
                          Text('Focar câmera'),
                        ],
                      ),
                    ),
                    if (onClone != null)
                      const PopupMenuItem(
                        value: 'clone',
                        child: Row(
                          children: [
                            Icon(Icons.copy_outlined, size: 18),
                            SizedBox(width: 8),
                            Text('Clonar câmera'),
                          ],
                        ),
                      ),
                    if (camera!.availableChannels.length > 1) ...[
                      const PopupMenuDivider(),
                      for (final channel in camera!.availableChannels)
                        PopupMenuItem(
                          value: 'channel:${channel.id}',
                          child: Row(
                            children: [
                              Icon(
                                channel.id == camera!.activeChannel?.id
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                size: 18,
                                color: channel.id == camera!.activeChannel?.id
                                    ? Theme.of(context).colorScheme.primary
                                    : Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  channel.label,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _VideoLayout extends StatefulWidget {
  const _VideoLayout({
    required this.session,
    required this.controller,
    this.slotIndex,
    this.onRenderBoxChanged,
    required this.child,
  });

  final RtspSession session;
  final VideoController controller;
  final int? slotIndex;
  final ValueChanged<Size>? onRenderBoxChanged;
  final Widget child;

  @override
  State<_VideoLayout> createState() => _VideoLayoutState();
}

class _VideoLayoutState extends State<_VideoLayout> {
  ({
    RtspSession session,
    VideoController controller,
    int generation,
    int? slotIndex,
    Size size,
  })?
  _lastLayout;
  int _layoutRevision = 0;

  @override
  Widget build(BuildContext context) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest * ratio;
        final session = widget.session;
        final controller = widget.controller;
        final generation = session.generation;
        final slotIndex = widget.slotIndex;
        final layout = (
          session: session,
          controller: controller,
          generation: generation,
          slotIndex: slotIndex,
          size: size,
        );
        if (layout != _lastLayout) {
          _lastLayout = layout;
          final revision = ++_layoutRevision;
          if (size.isFinite && !size.isEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted &&
                  revision == _layoutRevision &&
                  identical(widget.session, session) &&
                  session.generation == generation &&
                  widget.slotIndex == slotIndex &&
                  identical(session.videoController, controller)) {
                final onRenderBoxChanged = widget.onRenderBoxChanged;
                if (onRenderBoxChanged != null) {
                  onRenderBoxChanged(size);
                } else {
                  session.updateRenderBox(size);
                }
              }
            });
          }
        }
        return widget.child;
      },
    );
  }
}

class MonitorEmptyView extends StatelessWidget {
  const MonitorEmptyView({required this.message, super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.white70, fontSize: 16),
      ),
    ),
  );
}
