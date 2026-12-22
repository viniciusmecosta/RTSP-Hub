class RtspLiveTuning {
  static const hwdecEnvironmentKey = 'RTSP_HUB_HWDEC';
  static const softwareVideoEnvironmentKey = 'RTSP_HUB_SOFTWARE_VIDEO';
  static const lavcThreadsEnvironmentKey = 'RTSP_HUB_LAVC_THREADS';
  static const hwdecExtraFramesEnvironmentKey = 'RTSP_HUB_HWDEC_EXTRA_FRAMES';
  static final _digitsOnly = RegExp(r'^\d+$');

  static Map<String, String> properties({
    required List<String> protocolWhitelist,
  }) => {
    'cache': 'no',
    'cache-on-disk': 'no',
    'cache-pause': 'no',
    'untimed': 'yes',
    'framedrop': 'vo',
    'vd-lavc-fast': 'yes',
    'vd-lavc-skiploopfilter': 'all',
    'video-latency-hacks': 'yes',
    'rtsp-transport': 'tcp',
    'demuxer-lavf-analyzeduration': '1',
    'demuxer-readahead-secs': '0.2',
    'demuxer-lavf-o': [
      'strict=experimental',
      'protocol_whitelist=[${protocolWhitelist.join(',')}]',
    ].join(','),
  };

  static String? hwdecOverride(Map<String, String> environment) {
    final value = environment[hwdecEnvironmentKey]?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  static bool softwareVideo(Map<String, String> environment) =>
      environment[softwareVideoEnvironmentKey]?.trim() == '1';

  static Map<String, String> decodeOverrides(Map<String, String> environment) {
    final overrides = <String, String>{};
    final threads = _parseBoundedInt(
      environment[lavcThreadsEnvironmentKey],
      min: 0,
      max: 16,
    );
    if (threads != null) overrides['vd-lavc-threads'] = '$threads';
    final extraFrames = _parseBoundedInt(
      environment[hwdecExtraFramesEnvironmentKey],
      min: 0,
      max: 32,
    );
    if (extraFrames != null) overrides['hwdec-extra-frames'] = '$extraFrames';
    return overrides;
  }

  static int? _parseBoundedInt(
    String? raw, {
    required int min,
    required int max,
  }) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty || !_digitsOnly.hasMatch(trimmed)) {
      return null;
    }
    final parsed = int.tryParse(trimmed);
    if (parsed == null || parsed < min || parsed > max) return null;
    return parsed;
  }
}
