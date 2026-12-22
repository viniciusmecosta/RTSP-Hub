import 'session_metrics.dart';

typedef DropSample = ({int droppedFrames, int totalFrames});

enum DropWindowDiscard {
  baseline,
  shortWindow,
  noDelta,
  noNominalFps,
  noExpectedFrames,
}

final class DropWindowState {
  const DropWindowState({this.decodeDrops, this.renderDrops, this.atMs});

  static const initial = DropWindowState();

  final int? decodeDrops;
  final int? renderDrops;
  final int? atMs;
}

typedef DropWindowStep = ({
  DropWindowState next,
  DropSample? sample,
  DropWindowDiscard? discard,
});

DropWindowStep advanceDropWindow(
  DropWindowState state, {
  required int nowMs,
  required MetricValue<int> decodeDrops,
  required MetricValue<int> renderDrops,
  required double? nominalFps,
}) {
  int? delta(MetricValue<int> current, int? previous) => switch (current) {
    MetricKnown<int>(:final value) =>
      previous == null || value < previous ? null : value - previous,
    _ => null,
  };
  int? nextBase(MetricValue<int> current) => switch (current) {
    MetricKnown<int>(:final value) => value,
    _ => null,
  };
  final next = DropWindowState(
    decodeDrops: nextBase(decodeDrops),
    renderDrops: nextBase(renderDrops),
    atMs: nowMs,
  );
  DropWindowStep skipped(DropWindowDiscard reason) =>
      (next: next, sample: null, discard: reason);
  final prevAt = state.atMs;
  final decodeDelta = delta(decodeDrops, state.decodeDrops);
  final renderDelta = delta(renderDrops, state.renderDrops);
  if (prevAt == null) return skipped(DropWindowDiscard.baseline);
  final dtMs = nowMs - prevAt;
  if (dtMs < 1000) return skipped(DropWindowDiscard.shortWindow);
  if (decodeDelta == null && renderDelta == null) {
    return skipped(DropWindowDiscard.noDelta);
  }
  if (nominalFps == null || !nominalFps.isFinite || nominalFps <= 0) {
    return skipped(DropWindowDiscard.noNominalFps);
  }
  final expected = (nominalFps * dtMs / 1000.0).round();
  if (expected <= 0) return skipped(DropWindowDiscard.noExpectedFrames);
  return (
    next: next,
    sample: (
      droppedFrames: (decodeDelta ?? 0) + (renderDelta ?? 0),
      totalFrames: expected,
    ),
    discard: null,
  );
}
