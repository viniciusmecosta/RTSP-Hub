/// Ajustes do libmpv para câmeras ao vivo.
///
/// O media_kit usa padrões de reprodução de arquivo (cache ligado e sincronia
/// pelo relógio dos quadros). Em RTSP isso acumula atraso e congela a imagem
/// em máquinas fracas; aqui cada quadro é exibido assim que decodificado.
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
    // Decodificação mais leve (sem filtro de suavização): acompanha a câmera
    // em CPUs fracas sem acumular atraso. Não deixa a imagem cinza.
    'vd-lavc-fast': 'yes',
    'vd-lavc-skiploopfilter': 'all',
    'video-latency-hacks': 'yes',
    'rtsp-transport': 'tcp',
    'demuxer-lavf-analyzeduration': '1',
    // Lê no máximo 0,2 s à frente: evita acumular atraso em CPU fraca.
    'demuxer-readahead-secs': '0.2',
    // Sem nobuffer/discardcorrupt: descartar pacotes deixava a imagem cinza.
    'demuxer-lavf-o': [
      'strict=experimental',
      'protocol_whitelist=[${protocolWhitelist.join(',')}]',
    ].join(','),
  };

  /// Decodificador forçado pela variável de ambiente, ou `null` para o padrão.
  static String? hwdecOverride(Map<String, String> environment) {
    final value = environment[hwdecEnvironmentKey]?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  /// Força o desenho do vídeo pela CPU (comportamento anterior à 0.1.4).
  static bool softwareVideo(Map<String, String> environment) =>
      environment[softwareVideoEnvironmentKey]?.trim() == '1';
}
