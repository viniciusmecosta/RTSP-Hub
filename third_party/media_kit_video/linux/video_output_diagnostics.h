#ifndef LINUX_VIDEO_OUTPUT_DIAGNOSTICS_H_
#define LINUX_VIDEO_OUTPUT_DIAGNOSTICS_H_

#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <mutex>
#include <utility>
#include <vector>

namespace video_output_diagnostics_detail {

constexpr std::array<int64_t, 155> BuildLimits() {
  std::array<int64_t, 155> limits{};
  size_t n = 0;
  for (int64_t us = 250; us <= 8000; us += 250) limits[n++] = us;
  for (int64_t us = 9000; us <= 128000; us += 1000) limits[n++] = us;
  limits[n++] = 256000;
  limits[n++] = 512000;
  limits[n++] = 1000000;
  return limits;
}

}

inline constexpr std::array<int64_t, 155> kVideoTimingLimitsUs =
    video_output_diagnostics_detail::BuildLimits();

inline constexpr int64_t kPopulateBatchGapUs = 4000;
inline constexpr int64_t kNoTimeUs = std::numeric_limits<int64_t>::min();
inline constexpr uint64_t kFrameInfoPresent = 1 << 0;
inline constexpr uint64_t kFrameInfoRedraw = 1 << 1;
inline constexpr uint64_t kFrameInfoRepeat = 1 << 2;

using VideoClock = int64_t (*)();

enum class SizeQueryOrigin { kPopulate, kNotify };

enum class VideoRenderer : uint8_t { kUnknown = 0, kGl = 1, kSw = 2 };

inline const char* VideoRendererName(VideoRenderer renderer) {
  switch (renderer) {
    case VideoRenderer::kGl:
      return "gl";
    case VideoRenderer::kSw:
      return "sw";
    default:
      return "unknown";
  }
}

inline int32_t CurrentThreadId() {
  return static_cast<int32_t>(::syscall(SYS_gettid));
}

struct VideoTiming {
  inline static constexpr size_t kBuckets = kVideoTimingLimitsUs.size() + 1;
  int64_t count = 0;
  int64_t sum_us = 0;
  int64_t max_us = 0;
  std::array<int64_t, kBuckets> buckets{};

  int64_t P95Us() const {
    auto rank = count - count / 20;
    for (size_t i = 0; i < kVideoTimingLimitsUs.size(); ++i) {
      rank -= buckets[i];
      if (rank <= 0) {
        return kVideoTimingLimitsUs[i] < max_us ? kVideoTimingLimitsUs[i]
                                                : max_us;
      }
    }
    return max_us;
  }
};

class AtomicVideoTiming {
 public:
  AtomicVideoTiming() {
    for (auto& bucket : buckets_) bucket.store(0, std::memory_order_relaxed);
  }

  void Add(int64_t us) {
    if (us < 0) us = 0;
    count_.fetch_add(1, std::memory_order_relaxed);
    sum_us_.fetch_add(us, std::memory_order_relaxed);
    auto limit = std::lower_bound(kVideoTimingLimitsUs.begin(),
                                  kVideoTimingLimitsUs.end(), us);
    buckets_[static_cast<size_t>(limit - kVideoTimingLimitsUs.begin())]
        .fetch_add(1, std::memory_order_relaxed);
    auto current = max_us_.load(std::memory_order_relaxed);
    while (us > current &&
           !max_us_.compare_exchange_weak(current, us,
                                          std::memory_order_relaxed,
                                          std::memory_order_relaxed)) {
    }
  }

  VideoTiming Snapshot() const {
    VideoTiming timing;
    for (size_t i = 0; i < buckets_.size(); ++i) {
      timing.buckets[i] = buckets_[i].load(std::memory_order_relaxed);
    }
    timing.max_us = max_us_.load(std::memory_order_relaxed);
    timing.sum_us = sum_us_.load(std::memory_order_relaxed);
    timing.count = count_.load(std::memory_order_relaxed);
    return timing;
  }

 private:
  std::atomic<int64_t> count_{0};
  std::atomic<int64_t> sum_us_{0};
  std::atomic<int64_t> max_us_{0};
  std::array<std::atomic<int64_t>, VideoTiming::kBuckets> buckets_;
};

struct LinuxVideoOutputStats {
  std::atomic<int64_t> update_callbacks{0};
  std::atomic<int64_t> populates{0};
  std::atomic<int64_t> renders{0};
  std::atomic<int64_t> resizes{0};
  std::atomic<int64_t> size_queries_populate{0};
  std::atomic<int64_t> size_queries_notify{0};
  std::atomic<int64_t> context_switch_pairs{0};
  std::atomic<int64_t> updates_frame{0};
  std::atomic<int64_t> updates_empty{0};
  std::atomic<int64_t> renders_new{0};
  std::atomic<int64_t> renders_redraw{0};
  std::atomic<int64_t> renders_repeat{0};
  std::atomic<int64_t> renders_no_frame{0};
  std::atomic<int64_t> frame_info_unavailable{0};
  AtomicVideoTiming populate;
  AtomicVideoTiming render;
  AtomicVideoTiming make_current;
  AtomicVideoTiming present_interval;
  std::atomic<int64_t> last_new_render_us{kNoTimeUs};
  std::atomic<uint64_t> last_new_render_epoch{0};
  std::atomic<int32_t> last_thread_id{0};
  std::atomic<int64_t> texture_id{0};
  std::atomic<uint8_t> renderer{static_cast<uint8_t>(VideoRenderer::kUnknown)};
};

struct LinuxVideoOutputSnapshot {
  int64_t update_callbacks = 0;
  int64_t populates = 0;
  int64_t renders = 0;
  int64_t resizes = 0;
  int64_t size_queries_populate = 0;
  int64_t size_queries_notify = 0;
  int64_t context_switch_pairs = 0;
  int64_t updates_frame = 0;
  int64_t updates_empty = 0;
  int64_t renders_new = 0;
  int64_t renders_redraw = 0;
  int64_t renders_repeat = 0;
  int64_t renders_no_frame = 0;
  int64_t frame_info_unavailable = 0;
  VideoTiming populate;
  VideoTiming render;
  VideoTiming make_current;
  VideoTiming present_interval;
  int32_t last_thread_id = 0;
  int64_t texture_id = 0;
  const char* renderer = "unknown";

  int64_t size_queries() const {
    return size_queries_populate + size_queries_notify;
  }
};

struct VideoDiagnosticsShared {
  explicit VideoDiagnosticsShared(VideoClock clock) : now(clock) {}

  void SetEnabled(bool value) {
    if (value && !enabled.load(std::memory_order_relaxed)) {
      batch_sum_us.store(0, std::memory_order_relaxed);
      last_populate_end_us.store(kNoTimeUs, std::memory_order_relaxed);
      epoch.fetch_add(1, std::memory_order_relaxed);
    }
    enabled.store(value, std::memory_order_relaxed);
  }

  const VideoClock now;
  std::atomic<bool> enabled{false};
  std::atomic<uint64_t> epoch{0};
  AtomicVideoTiming populate_batch;
  std::atomic<int64_t> batch_sum_us{0};
  std::atomic<int64_t> last_populate_end_us{kNoTimeUs};
};

class PopulateTrace;

class VideoOutputDiagnostics {
 public:
  VideoOutputDiagnostics(int64_t output_id,
                         std::shared_ptr<VideoDiagnosticsShared> shared)
      : id(output_id), shared_(std::move(shared)) {}

  const int64_t id;
  LinuxVideoOutputStats stats;

  bool Enabled() const {
    return shared_->enabled.load(std::memory_order_relaxed);
  }

  void UpdateCallback() {
    if (!Enabled()) return;
    stats.update_callbacks.fetch_add(1, std::memory_order_relaxed);
  }

  void Resize() {
    if (!Enabled()) return;
    stats.resizes.fetch_add(1, std::memory_order_relaxed);
  }

  void SizeQuery(SizeQueryOrigin origin) {
    if (!Enabled()) return;
    (origin == SizeQueryOrigin::kPopulate ? stats.size_queries_populate
                                          : stats.size_queries_notify)
        .fetch_add(1, std::memory_order_relaxed);
  }

  void SetTextureId(int64_t texture_id) {
    stats.texture_id.store(texture_id, std::memory_order_relaxed);
  }

  void SetRenderer(VideoRenderer renderer) {
    stats.renderer.store(static_cast<uint8_t>(renderer),
                         std::memory_order_relaxed);
  }

  inline PopulateTrace BeginPopulate();

  LinuxVideoOutputSnapshot Snapshot() const {
    LinuxVideoOutputSnapshot out;
    out.renders_new = stats.renders_new.load(std::memory_order_relaxed);
    out.renders_redraw = stats.renders_redraw.load(std::memory_order_relaxed);
    out.renders_repeat = stats.renders_repeat.load(std::memory_order_relaxed);
    out.renders_no_frame =
        stats.renders_no_frame.load(std::memory_order_relaxed);
    out.frame_info_unavailable =
        stats.frame_info_unavailable.load(std::memory_order_relaxed);
    out.renders = stats.renders.load(std::memory_order_relaxed);
    out.updates_frame = stats.updates_frame.load(std::memory_order_relaxed);
    out.updates_empty = stats.updates_empty.load(std::memory_order_relaxed);
    out.context_switch_pairs =
        stats.context_switch_pairs.load(std::memory_order_relaxed);
    out.size_queries_populate =
        stats.size_queries_populate.load(std::memory_order_relaxed);
    out.size_queries_notify =
        stats.size_queries_notify.load(std::memory_order_relaxed);
    out.resizes = stats.resizes.load(std::memory_order_relaxed);
    out.populates = stats.populates.load(std::memory_order_relaxed);
    out.update_callbacks =
        stats.update_callbacks.load(std::memory_order_relaxed);
    out.populate = stats.populate.Snapshot();
    out.render = stats.render.Snapshot();
    out.make_current = stats.make_current.Snapshot();
    out.present_interval = stats.present_interval.Snapshot();
    out.last_thread_id = stats.last_thread_id.load(std::memory_order_relaxed);
    out.texture_id = stats.texture_id.load(std::memory_order_relaxed);
    out.renderer = VideoRendererName(static_cast<VideoRenderer>(
        stats.renderer.load(std::memory_order_relaxed)));
    return out;
  }

  const std::shared_ptr<VideoDiagnosticsShared>& shared() const {
    return shared_;
  }

 private:
  friend class PopulateTrace;

  int64_t Now() const { return shared_->now(); }

  std::shared_ptr<VideoDiagnosticsShared> shared_;
};

class PopulateTrace {
 public:
  PopulateTrace() = default;
  PopulateTrace(const PopulateTrace&) = delete;
  PopulateTrace& operator=(const PopulateTrace&) = delete;

  PopulateTrace(PopulateTrace&& other) noexcept { *this = std::move(other); }

  PopulateTrace& operator=(PopulateTrace&& other) noexcept {
    if (this != &other) {
      End();
      diag_ = std::exchange(other.diag_, nullptr);
      start_us_ = other.start_us_;
      pair_us_ = other.pair_us_;
      outcome_ = other.outcome_;
    }
    return *this;
  }

  ~PopulateTrace() { End(); }

  bool active() const { return diag_ != nullptr; }

  int64_t Mark() const { return diag_ ? diag_->Now() : 0; }

  void AddMakeCurrent(int64_t start_us) {
    if (!diag_) return;
    pair_us_ += diag_->Now() - start_us;
  }

  void SwitchPairDone() {
    if (!diag_) return;
    diag_->stats.make_current.Add(pair_us_);
    pair_us_ = 0;
    diag_->stats.context_switch_pairs.fetch_add(1, std::memory_order_relaxed);
  }

  void UpdateResult(bool frame_pending) {
    if (!diag_) return;
    (frame_pending ? diag_->stats.updates_frame : diag_->stats.updates_empty)
        .fetch_add(1, std::memory_order_relaxed);
  }

  void FrameInfo(int status, uint64_t flags) {
    if (!diag_) return;
    if (status < 0) {
      outcome_ = Outcome::kUnavailable;
    } else if ((flags & kFrameInfoPresent) == 0) {
      outcome_ = Outcome::kNoFrame;
    } else if ((flags & kFrameInfoRedraw) != 0) {
      outcome_ = Outcome::kRedraw;
    } else if ((flags & kFrameInfoRepeat) != 0) {
      outcome_ = Outcome::kRepeat;
    } else {
      outcome_ = Outcome::kNew;
    }
  }

  void RenderDone(int64_t start_us) {
    if (!diag_) return;
    auto& stats = diag_->stats;
    const auto now = diag_->Now();
    stats.render.Add(now - start_us);
    stats.renders.fetch_add(1, std::memory_order_relaxed);
    switch (outcome_) {
      case Outcome::kUnavailable:
        stats.frame_info_unavailable.fetch_add(1, std::memory_order_relaxed);
        break;
      case Outcome::kNoFrame:
        stats.renders_no_frame.fetch_add(1, std::memory_order_relaxed);
        break;
      case Outcome::kRedraw:
        stats.renders_redraw.fetch_add(1, std::memory_order_relaxed);
        break;
      case Outcome::kRepeat:
        stats.renders_repeat.fetch_add(1, std::memory_order_relaxed);
        break;
      case Outcome::kNew: {
        const auto epoch =
            diag_->shared_->epoch.load(std::memory_order_relaxed);
        const auto previous =
            stats.last_new_render_us.load(std::memory_order_relaxed);
        if (previous != kNoTimeUs &&
            stats.last_new_render_epoch.load(std::memory_order_relaxed) ==
                epoch) {
          stats.present_interval.Add(now - previous);
        }
        stats.last_new_render_us.store(now, std::memory_order_relaxed);
        stats.last_new_render_epoch.store(epoch, std::memory_order_relaxed);
        stats.renders_new.fetch_add(1, std::memory_order_relaxed);
        break;
      }
      case Outcome::kNone:
        break;
    }
    outcome_ = Outcome::kNone;
  }

  void End() {
    if (!diag_) return;
    auto* diag = std::exchange(diag_, nullptr);
    const auto end = diag->Now();
    const auto duration = end - start_us_;
    diag->stats.populate.Add(duration);
    auto& shared = *diag->shared_;
    shared.batch_sum_us.fetch_add(duration < 0 ? 0 : duration,
                                  std::memory_order_relaxed);
    shared.last_populate_end_us.store(end, std::memory_order_relaxed);
  }

 private:
  friend class VideoOutputDiagnostics;

  enum class Outcome { kNone, kUnavailable, kNoFrame, kRedraw, kRepeat, kNew };

  VideoOutputDiagnostics* diag_ = nullptr;
  int64_t start_us_ = 0;
  int64_t pair_us_ = 0;
  Outcome outcome_ = Outcome::kNone;
};

inline PopulateTrace VideoOutputDiagnostics::BeginPopulate() {
  PopulateTrace trace;
  if (!Enabled()) return trace;
  stats.populates.fetch_add(1, std::memory_order_relaxed);
  trace.diag_ = this;
  trace.start_us_ = Now();
  stats.last_thread_id.store(CurrentThreadId(), std::memory_order_relaxed);
  const auto last = shared_->last_populate_end_us.load(std::memory_order_relaxed);
  if (last != kNoTimeUs && trace.start_us_ - last > kPopulateBatchGapUs) {
    const auto batch =
        shared_->batch_sum_us.exchange(0, std::memory_order_relaxed);
    if (batch > 0) shared_->populate_batch.Add(batch);
  }
  return trace;
}

template <class Mutex>
class BasicVideoDiagnosticsRegistry {
 public:
  explicit BasicVideoDiagnosticsRegistry(VideoClock clock)
      : shared_(std::make_shared<VideoDiagnosticsShared>(clock)) {}

  const std::shared_ptr<VideoDiagnosticsShared>& shared() const {
    return shared_;
  }

  bool Enabled() const {
    return shared_->enabled.load(std::memory_order_relaxed);
  }

  void SetEnabled(bool enabled) { shared_->SetEnabled(enabled); }

  std::shared_ptr<VideoOutputDiagnostics> Add() {
    std::lock_guard<Mutex> lock(mutex_);
    auto output =
        std::make_shared<VideoOutputDiagnostics>(++next_id_, shared_);
    outputs_.push_back(output);
    return output;
  }

  void Remove(int64_t id) {
    std::lock_guard<Mutex> lock(mutex_);
    outputs_.erase(
        std::remove_if(outputs_.begin(), outputs_.end(),
                       [id](const auto& output) { return output->id == id; }),
        outputs_.end());
  }

  bool TryList(std::vector<std::shared_ptr<VideoOutputDiagnostics>>& out) {
    std::unique_lock<Mutex> lock(mutex_, std::try_to_lock);
    if (!lock.owns_lock()) return false;
    out = outputs_;
    return true;
  }

  Mutex& mutex_for_test() { return mutex_; }

 private:
  std::shared_ptr<VideoDiagnosticsShared> shared_;
  Mutex mutex_;
  int64_t next_id_ = 0;
  std::vector<std::shared_ptr<VideoOutputDiagnostics>> outputs_;
};

using VideoDiagnosticsRegistry = BasicVideoDiagnosticsRegistry<std::mutex>;

#endif
