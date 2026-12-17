/// Mantém o vídeo perto do ao vivo.
///
/// Quando a decodificação não acompanha a câmera (CPU fraca), os pacotes se
/// acumulam e o atraso cresce sem limite. Depois de [strikesToResync] leituras
/// seguidas acima de [maxBufferedSeconds], a sessão deve reconectar para voltar
/// ao ao vivo.
class RtspLatencyGuard {
  RtspLatencyGuard({this.maxBufferedSeconds = 2.0, this.strikesToResync = 2});

  final double maxBufferedSeconds;
  final int strikesToResync;
  int _strikes = 0;

  bool shouldResync(double? bufferedSeconds) {
    if (bufferedSeconds == null || !bufferedSeconds.isFinite) return false;
    if (bufferedSeconds <= maxBufferedSeconds) {
      _strikes = 0;
      return false;
    }
    _strikes++;
    if (_strikes < strikesToResync) return false;
    _strikes = 0;
    return true;
  }

  void reset() => _strikes = 0;
}
