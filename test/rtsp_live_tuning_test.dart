import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_live_tuning.dart';

void main() {
  test('plays live streams without cache or clock sync', () {
    final properties = RtspLiveTuning.properties(
      protocolWhitelist: const ['rtsp', 'tcp'],
    );

    expect(properties['cache'], 'no');
    expect(properties['untimed'], 'yes');
    expect(properties['rtsp-transport'], 'tcp');
    expect(properties['framedrop'], 'vo');
    expect(properties['vd-lavc-skiploopfilter'], 'all');
    expect(
      properties['demuxer-lavf-o'],
      contains('protocol_whitelist=[rtsp,tcp]'),
    );
    expect(properties['demuxer-lavf-o'], isNot(contains('discardcorrupt')));
    expect(properties['demuxer-readahead-secs'], '0.2');
  });

  test('hardware decoder can be forced by environment', () {
    expect(RtspLiveTuning.hwdecOverride(const {}), isNull);
    expect(RtspLiveTuning.hwdecOverride(const {'RTSP_HUB_HWDEC': ' '}), isNull);
    expect(
      RtspLiveTuning.hwdecOverride(const {'RTSP_HUB_HWDEC': 'vaapi-copy'}),
      'vaapi-copy',
    );
  });

  test('software video fallback is opt-in', () {
    expect(RtspLiveTuning.softwareVideo(const {}), isFalse);
    expect(
      RtspLiveTuning.softwareVideo(const {'RTSP_HUB_SOFTWARE_VIDEO': '1'}),
      isTrue,
    );
  });
}
