/// Tamanho da textura de vídeo para uma célula do monitor.
///
/// Desenhar cada câmera na resolução original gasta GPU à toa numa grade: uma
/// célula de 480×270 não precisa de uma textura 1920×1080. A textura mantém a
/// proporção do vídeo e cobre a célula (vale para "contain", "fill" e "smart"),
/// sem nunca ampliar além do vídeo original.
class RtspRenderSize {
  const RtspRenderSize(this.width, this.height);

  final int width;
  final int height;

  /// `null` quando a resolução original já é adequada.
  static RtspRenderSize? fit({
    required int videoWidth,
    required int videoHeight,
    required double boxWidth,
    required double boxHeight,
  }) {
    if (videoWidth <= 0 ||
        videoHeight <= 0 ||
        boxWidth <= 0 ||
        boxHeight <= 0) {
      return null;
    }
    final scale = [
      boxWidth / videoWidth,
      boxHeight / videoHeight,
    ].reduce((a, b) => a > b ? a : b);
    // Ganho pequeno não compensa redimensionar a textura.
    if (scale >= 0.85) return null;
    int even(double value) => (value.ceil() + 1) & ~1;
    final width = even(videoWidth * scale).clamp(64, videoWidth);
    final height = even(videoHeight * scale).clamp(64, videoHeight);
    return RtspRenderSize(width, height);
  }

  /// Evita redimensionar a textura por variações pequenas da célula.
  bool closeTo(RtspRenderSize? other) =>
      other != null &&
      (width - other.width).abs() <= width * 0.1 &&
      (height - other.height).abs() <= height * 0.1;

  @override
  bool operator ==(Object other) =>
      other is RtspRenderSize && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(width, height);

  @override
  String toString() => '${width}x$height';
}
