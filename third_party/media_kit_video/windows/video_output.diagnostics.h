#ifndef VIDEO_OUTPUT_DIAGNOSTICS_H_
#define VIDEO_OUTPUT_DIAGNOSTICS_H_

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <iterator>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>

struct VideoTiming {
  inline static constexpr int64_t limits_us[] = {
      0,     1,     2,     4,     8,     16,     32,     64,     125,
      250,   500,   1000,  2000,  4000,  8000,   12000,  16000,  24000,
      32000, 48000, 64000, 96000, 128000, 256000, 512000, 1000000};
  int64_t count = 0;
  int64_t sum_us = 0;
  int64_t max_us = 0;
  std::array<int64_t, std::size(limits_us) + 1> buckets{};

  void Add(int64_t us) {
    ++count;
    sum_us += us;
    if (us > max_us) max_us = us;
    size_t bucket = 0;
    while (bucket < std::size(limits_us) && us > limits_us[bucket]) ++bucket;
    ++buckets[bucket];
  }

  int64_t P95Us() const {
    auto rank = count - count / 20;
    for (size_t i = 0; i < std::size(limits_us); ++i) {
      rank -= buckets[i];
      if (rank <= 0) return limits_us[i] < max_us ? limits_us[i] : max_us;
    }
    return max_us;
  }
};

struct VideoOutputStats {
  VideoTiming queue, resize, render, gl_finish, draw_wait, read_wait, copy, flush;
  int64_t enqueued = 0;
  int64_t queue_depth_max = 0;
  int64_t skipped_render = 0;
  int64_t skipped_release = 0;
  const char* renderer = "unknown";
  bool angle_fallback = false;
  bool angle_partial = false;
  bool destroying = false;
  bool destroy_without_texture = false;
  bool closed = false;
};

class VideoOutputDiagnostics {
 public:
  using Clock = std::chrono::steady_clock;
  using Timing = VideoTiming VideoOutputStats::*;

  VideoOutputDiagnostics(int64_t id,
                         std::shared_ptr<const std::atomic<bool>> enabled)
      : output_id(id), enabled_(std::move(enabled)) {}

  const int64_t output_id;

  bool Enabled() const { return enabled_->load(std::memory_order_relaxed); }

  template <class F>
  void Update(F update) {
    std::lock_guard<std::mutex> lock(mutex_);
    update(stats_);
  }

  std::optional<VideoOutputStats> TryRead() {
    std::unique_lock<std::mutex> lock(mutex_, std::try_to_lock);
    if (!lock) return std::nullopt;
    return stats_;
  }

  void Enqueued(size_t depth) {
    Update([depth](auto& stats) {
      ++stats.enqueued;
      const auto size = static_cast<int64_t>(depth);
      if (size > stats.queue_depth_max) stats.queue_depth_max = size;
    });
  }

  void Started(Clock::time_point start) {
    Record(&VideoOutputStats::queue, start);
  }

  void Record(Timing timing, Clock::time_point start) {
    const auto us = std::chrono::duration_cast<std::chrono::microseconds>(
                        Clock::now() - start)
                        .count();
    Update([=](auto& stats) { (stats.*timing).Add(us); });
  }

  class Timer {
   public:
    Timer(VideoOutputDiagnostics* diagnostics, Timing timing)
        : diagnostics_(diagnostics),
          timing_(timing),
          start_(diagnostics ? Clock::now() : Clock::time_point{}) {}

    ~Timer() {
      if (diagnostics_) diagnostics_->Record(timing_, start_);
    }

   private:
    VideoOutputDiagnostics* diagnostics_;
    Timing timing_;
    Clock::time_point start_;
  };

 private:
  std::shared_ptr<const std::atomic<bool>> enabled_;
  std::mutex mutex_;
  VideoOutputStats stats_;
};

#endif
