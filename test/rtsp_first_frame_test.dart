import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';

void main() {
  test('ignores 1x1 placeholder texture before a real frame arrives', () {
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: const Rect.fromLTWH(0, 0, 1, 1),
        videoWidth: 1920,
        videoHeight: 1080,
      ),
      isFalse,
    );
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: const Rect.fromLTWH(0, 0, 1, 1),
        videoWidth: null,
        videoHeight: null,
      ),
      isFalse,
    );
  });

  test('requires positive video dimensions in addition to texture rect', () {
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: const Rect.fromLTWH(0, 0, 1280, 720),
        videoWidth: 0,
        videoHeight: 720,
      ),
      isFalse,
    );
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: const Rect.fromLTWH(0, 0, 1280, 720),
        videoWidth: 1280,
        videoHeight: null,
      ),
      isFalse,
    );
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: null,
        videoWidth: 1280,
        videoHeight: 720,
      ),
      isFalse,
    );
  });

  test('accepts real rendered video frame dimensions', () {
    expect(
      RtspSession.hasRenderableFrame(
        videoRect: const Rect.fromLTWH(0, 0, 1280, 720),
        videoWidth: 1280,
        videoHeight: 720,
      ),
      isTrue,
    );
  });
}
