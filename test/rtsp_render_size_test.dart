import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_render_size.dart';

void main() {
  test('shrinks a 1080p stream to cover a small cell keeping aspect', () {
    final size = RtspRenderSize.fit(
      videoWidth: 1920,
      videoHeight: 1080,
      boxWidth: 640,
      boxHeight: 360,
    )!;
    expect(size.width, inInclusiveRange(640, 642));
    expect(size.height, inInclusiveRange(360, 362));
    expect(size.width.isEven && size.height.isEven, isTrue);
  });

  test('covers cells with a different aspect ratio', () {
    final size = RtspRenderSize.fit(
      videoWidth: 704,
      videoHeight: 576,
      boxWidth: 400,
      boxHeight: 200,
    )!;
    expect(size.width, greaterThanOrEqualTo(400));
    expect(size.height, greaterThanOrEqualTo(200));
    expect(size.width / size.height, closeTo(704 / 576, 0.02));
  });

  test('keeps native resolution when the cell is large enough', () {
    expect(
      RtspRenderSize.fit(
        videoWidth: 640,
        videoHeight: 360,
        boxWidth: 1920,
        boxHeight: 1080,
      ),
      isNull,
    );
    expect(
      RtspRenderSize.fit(
        videoWidth: 0,
        videoHeight: 360,
        boxWidth: 100,
        boxHeight: 100,
      ),
      isNull,
    );
  });

  test('ignores small changes', () {
    const a = RtspRenderSize(640, 360);
    expect(a.closeTo(const RtspRenderSize(660, 370)), isTrue);
    expect(a.closeTo(const RtspRenderSize(800, 450)), isFalse);
    expect(a.closeTo(null), isFalse);
  });

  test(
    'keeps the natural texture below the minimum and rejects invalid boxes',
    () {
      for (final (width, height) in [(32, 1280), (720, 32)]) {
        expect(
          RtspRenderSize.fit(
            videoWidth: width,
            videoHeight: height,
            boxWidth: 10,
            boxHeight: 10,
          ),
          isNull,
        );
      }
      for (final width in [double.nan, double.infinity, 0.0]) {
        expect(
          RtspRenderSize.fit(
            videoWidth: 1280,
            videoHeight: 720,
            boxWidth: width,
            boxHeight: 180,
          ),
          isNull,
        );
      }
    },
  );
}
