import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/features/monitor/application/engine/windows_video_queue.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_live_tuning.dart';

class _NativeBackend extends Fake implements NativePlayer {
  final events = <String>[];

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    events.add('$property=$value');
  }
}

class _FakePlayer extends Fake implements Player {
  _FakePlayer(this.backend);

  final _NativeBackend backend;

  @override
  PlatformPlayer? get platform => backend;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    backend.events.add('open');
  }
}

class _FakeFactory extends LegacyPlayerFactory {
  _FakeFactory(this.player);

  final _FakePlayer player;

  @override
  Player createPlayer(PlayerConfiguration configuration) => player;

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => throw UnimplementedError();
}

const _protocolWhitelist = [
  'rtsp',
  'tcp',
  'udp',
  'rtp',
  'tls',
  'crypto',
  'data',
  'file',
];

void main() {
  test('plays live streams without cache or clock sync', () {
    final properties = RtspLiveTuning.properties(
      protocolWhitelist: const ['rtsp', 'tcp'],
    );

    expect(properties['cache'], 'no');
    expect(properties['untimed'], 'yes');
    expect(properties['rtsp-transport'], 'tcp');
    expect(properties['framedrop'], 'decoder+vo');
    expect(properties['vd-lavc-skiploopfilter'], 'all');
    expect(properties['vd-lavc-threads'], '1');
    expect(properties['demuxer-lavf-probesize'], '32768');
    expect(properties['demuxer-lavf-o'], contains('fflags=nobuffer'));
    expect(properties['demuxer-lavf-o'], contains('flags=low_delay'));
    expect(properties['demuxer-lavf-o'], contains('max_delay=500000'));
    expect(
      properties['demuxer-lavf-o'],
      contains('protocol_whitelist=[rtsp,tcp]'),
    );
    expect(properties['demuxer-lavf-o'], isNot(contains('discardcorrupt')));
    expect(properties['demuxer-readahead-secs'], '0');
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

  test('decode overrides accept bounded integers and trim spaces', () {
    expect(RtspLiveTuning.decodeOverrides(const {}), isEmpty);
    expect(
      RtspLiveTuning.decodeOverrides(const {
        'RTSP_HUB_LAVC_THREADS': '0',
        'RTSP_HUB_HWDEC_EXTRA_FRAMES': '0',
      }),
      const {'vd-lavc-threads': '0', 'hwdec-extra-frames': '0'},
    );
    expect(
      RtspLiveTuning.decodeOverrides(const {
        'RTSP_HUB_LAVC_THREADS': '16',
        'RTSP_HUB_HWDEC_EXTRA_FRAMES': '32',
      }),
      const {'vd-lavc-threads': '16', 'hwdec-extra-frames': '32'},
    );
    expect(
      RtspLiveTuning.decodeOverrides(const {
        'RTSP_HUB_LAVC_THREADS': ' 04 ',
        'RTSP_HUB_HWDEC_EXTRA_FRAMES': ' 08 ',
      }),
      const {'vd-lavc-threads': '4', 'hwdec-extra-frames': '8'},
    );
  });

  test('decode overrides reject missing, blank, non-numeric, and out-of-range values', () {
    for (final invalid in [
      '',
      ' ',
      '-1',
      '+1',
      '1.5',
      'abc',
      '17',
      '99999999999999999999999',
    ]) {
      expect(
        RtspLiveTuning.decodeOverrides({'RTSP_HUB_LAVC_THREADS': invalid}),
        isEmpty,
        reason: 'threads=$invalid',
      );
    }

    for (final invalid in [
      '',
      ' ',
      '-1',
      '+1',
      '2.5',
      'auto',
      '33',
      '99999999999999999999999',
    ]) {
      expect(
        RtspLiveTuning.decodeOverrides({
          'RTSP_HUB_HWDEC_EXTRA_FRAMES': invalid,
        }),
        isEmpty,
        reason: 'extra=$invalid',
      );
    }

    expect(
      RtspLiveTuning.decodeOverrides(const {
        'RTSP_HUB_LAVC_THREADS': '17',
        'RTSP_HUB_HWDEC_EXTRA_FRAMES': '3',
      }),
      const {'hwdec-extra-frames': '3'},
    );
  });

  test('adapter constructs without injecting decode overrides', () {
    final adapter = LegacyPlaybackAdapter(
      factory: _FakeFactory(_FakePlayer(_NativeBackend())),
      resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
      bufferSize: 1024,
      windowsQueue: WindowsVideoQueue(mode: WindowsQueueMode.legacy),
    );
    expect(adapter.player, isA<_FakePlayer>());
  });

  test('adapter resolves decode overrides only on desktop', () {
    const env = {
      'RTSP_HUB_LAVC_THREADS': '1',
      'RTSP_HUB_HWDEC_EXTRA_FRAMES': '3',
    };
    expect(
      LegacyPlaybackAdapter.resolveDecodeOverrides(
        desktop: true,
        environment: () => env,
      ),
      const {'vd-lavc-threads': '1', 'hwdec-extra-frames': '3'},
    );
    expect(
      LegacyPlaybackAdapter.resolveDecodeOverrides(
        desktop: false,
        environment: () => throw UnsupportedError('Platform._environment'),
      ),
      isEmpty,
    );
  });

  test(
    'adapter prepare keeps base properties unchanged without overrides',
    () async {
      final backend = _NativeBackend();
      final adapter = LegacyPlaybackAdapter(
        factory: _FakeFactory(_FakePlayer(backend)),
        resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
        bufferSize: 1024 * 1024,
        windowsQueue: WindowsVideoQueue(mode: WindowsQueueMode.legacy),
        decodeOverrides: const {},
      );
      await adapter.prepare(liveTuning: true);
      expect(backend.events, [
        ...RtspLiveTuning.properties(protocolWhitelist: _protocolWhitelist)
            .entries
            .map((entry) => '${entry.key}=${entry.value}'),
        'aid=no',
      ]);

      backend.events.clear();
      await adapter.prepare(liveTuning: false);
      expect(backend.events, ['cache-on-disk=no', 'aid=no']);
    },
    testOn: 'vm',
  );

  test(
    'adapter prepare applies decode overrides before open on desktop only',
    () async {
      final desktopBackend = _NativeBackend();
      final desktopAdapter = LegacyPlaybackAdapter(
        factory: _FakeFactory(_FakePlayer(desktopBackend)),
        resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
        bufferSize: 1024 * 1024,
        windowsQueue: WindowsVideoQueue(mode: WindowsQueueMode.legacy),
        decodeOverrides: LegacyPlaybackAdapter.resolveDecodeOverrides(
          desktop: true,
          environment: () => const {
            'RTSP_HUB_LAVC_THREADS': '2',
            'RTSP_HUB_HWDEC_EXTRA_FRAMES': '3',
          },
        ),
      );
      await desktopAdapter.prepare(liveTuning: true);
      await desktopAdapter.open();
      final threadsIndex = desktopBackend.events.indexOf('vd-lavc-threads=2');
      final extraIndex = desktopBackend.events.indexOf('hwdec-extra-frames=3');
      final openIndex = desktopBackend.events.indexOf('open');
      expect(threadsIndex, greaterThanOrEqualTo(0));
      expect(extraIndex, greaterThanOrEqualTo(0));
      expect(threadsIndex, lessThan(openIndex));
      expect(extraIndex, lessThan(openIndex));

      final mobileBackend = _NativeBackend();
      final mobileAdapter = LegacyPlaybackAdapter(
        factory: _FakeFactory(_FakePlayer(mobileBackend)),
        resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
        bufferSize: 1024 * 1024,
        windowsQueue: WindowsVideoQueue(mode: WindowsQueueMode.legacy),
        decodeOverrides: LegacyPlaybackAdapter.resolveDecodeOverrides(
          desktop: false,
          environment: () => const {
            'RTSP_HUB_LAVC_THREADS': '2',
            'RTSP_HUB_HWDEC_EXTRA_FRAMES': '3',
          },
        ),
      );
      await mobileAdapter.prepare(liveTuning: true);
      expect(mobileBackend.events, contains('vd-lavc-threads=1'));
      expect(
        mobileBackend.events.any(
          (event) =>
              event == 'vd-lavc-threads=2' ||
              event.startsWith('hwdec-extra-frames='),
        ),
        isFalse,
      );
    },
    testOn: 'vm',
  );
}
