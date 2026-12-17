class RtspLiveTuning {
  static const hwdecEnvironmentKey = 'RTSP_HUB_HWDEC';
  static const softwareVideoEnvironmentKey = 'RTSP_HUB_SOFTWARE_VIDEO';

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
}
