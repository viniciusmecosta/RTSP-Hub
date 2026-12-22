#ifndef MEDIA_KIT_VIDEO_FRAME_PACER_H_
#define MEDIA_KIT_VIDEO_FRAME_PACER_H_

#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

using FramePacerSource = uintptr_t;

enum class FramePacerAction { kMarkNow, kArmTimer, kPending };

struct FramePacerDecision {
  FramePacerAction action = FramePacerAction::kMarkNow;
  int64_t delay_us = 0;
};

class FramePacer {
 public:
  static constexpr int64_t kMaxSampleUs = 200000;
  static constexpr int64_t kInactiveUs = 500000;
  static constexpr int64_t kMinPeriodUs = 17000;
  static constexpr int64_t kMaxPeriodUs = 50000;

  FramePacerDecision OnFrame(FramePacerSource source, int64_t now_us) {
    if (!enabled_) {
      return {};
    }
    Source& state = sources_[source];
    Sample(state, now_us);
    const int64_t period_us = PeriodUs(now_us);
    const bool passthrough =
        state.average_us == 0 || period_us < kMinPeriodUs;
    const bool due =
        !timer_armed_ && (!flushed_ || now_us - last_flush_us_ >= period_us);
    if (passthrough || due) {
      state.pending = false;
      Flushed(now_us);
      return {};
    }
    state.pending = true;
    if (timer_armed_) {
      return {FramePacerAction::kPending, 0};
    }
    timer_armed_ = true;
    return {FramePacerAction::kArmTimer, last_flush_us_ + period_us - now_us};
  }

  std::vector<FramePacerSource> OnTimer(int64_t now_us) {
    timer_armed_ = false;
    std::vector<FramePacerSource> ready = TakePending();
    if (!ready.empty()) {
      Flushed(now_us);
    }
    return ready;
  }

  void Remove(FramePacerSource source) { sources_.erase(source); }

  std::vector<FramePacerSource> SetEnabled(bool enabled) {
    enabled_ = enabled;
    if (enabled) {
      return {};
    }
    std::vector<FramePacerSource> ready = TakePending();
    sources_.clear();
    flushed_ = false;
    return ready;
  }

 private:
  struct Source {
    int64_t last_us = 0;
    int64_t average_us = 0;
    bool seen = false;
    bool pending = false;
  };

  static void Sample(Source& state, int64_t now_us) {
    const int64_t interval_us = now_us - state.last_us;
    if (state.seen && interval_us > 0 && interval_us <= kMaxSampleUs) {
      state.average_us =
          state.average_us == 0
              ? interval_us
              : state.average_us + (interval_us - state.average_us) / 8;
    }
    state.seen = true;
    state.last_us = now_us;
  }

  int64_t PeriodUs(int64_t now_us) const {
    int active = 0;
    int64_t shortest_us = 0;
    for (const auto& entry : sources_) {
      const Source& state = entry.second;
      if (now_us - state.last_us > kInactiveUs) {
        continue;
      }
      ++active;
      if (state.average_us != 0 &&
          (shortest_us == 0 || state.average_us < shortest_us)) {
        shortest_us = state.average_us;
      }
    }
    if (active < 2) {
      return 0;
    }
    const int64_t period_us = shortest_us * 9 / 10;
    return period_us > kMaxPeriodUs ? kMaxPeriodUs : period_us;
  }

  std::vector<FramePacerSource> TakePending() {
    std::vector<FramePacerSource> ready;
    for (auto& entry : sources_) {
      if (entry.second.pending) {
        entry.second.pending = false;
        ready.push_back(entry.first);
      }
    }
    return ready;
  }

  void Flushed(int64_t now_us) {
    last_flush_us_ = now_us;
    flushed_ = true;
  }

  std::unordered_map<FramePacerSource, Source> sources_;
  int64_t last_flush_us_ = 0;
  bool enabled_ = false;
  bool flushed_ = false;
  bool timer_armed_ = false;
};

class SharedFramePacer {
 public:
  template <typename Arm>
  bool OnFrame(FramePacerSource source, int64_t now_us, Arm arm) {
    std::lock_guard<std::mutex> lock(mutex_);
    const FramePacerDecision decision = pacer_.OnFrame(source, now_us);
    if (decision.action == FramePacerAction::kArmTimer) {
      arm(decision.delay_us);
    }
    return decision.action == FramePacerAction::kMarkNow;
  }

  template <typename Fired>
  std::vector<FramePacerSource> OnTimer(int64_t now_us, Fired fired) {
    std::lock_guard<std::mutex> lock(mutex_);
    fired();
    return pacer_.OnTimer(now_us);
  }

  void Remove(FramePacerSource source) {
    std::lock_guard<std::mutex> lock(mutex_);
    pacer_.Remove(source);
  }

  std::vector<FramePacerSource> SetEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(mutex_);
    return pacer_.SetEnabled(enabled);
  }

  template <typename Action>
  void Locked(Action action) {
    std::lock_guard<std::mutex> lock(mutex_);
    action();
  }

 private:
  std::mutex mutex_;
  FramePacer pacer_;
};

#endif
