class RtspRenderSize {
  const RtspRenderSize(this.width, this.height);

  final int width;
  final int height;

  static RtspRenderSize? fit({
    required int videoWidth,
    required int videoHeight,
    required double boxWidth,
    required double boxHeight,
  }) {
    const minSide = 64;
    if (videoWidth < minSide ||
        videoHeight < minSide ||
        !boxWidth.isFinite ||
        !boxHeight.isFinite ||
        boxWidth <= 0 ||
        boxHeight <= 0) {
      return null;
    }
    final scale = [
      boxWidth / videoWidth,
      boxHeight / videoHeight,
    ].reduce((a, b) => a > b ? a : b);
    if (scale >= 0.85) return null;
    int even(double value) => (value.ceil() + 1) & ~1;
    final width = even(videoWidth * scale).clamp(minSide, videoWidth);
    final height = even(videoHeight * scale).clamp(minSide, videoHeight);
    return RtspRenderSize(width, height);
  }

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
