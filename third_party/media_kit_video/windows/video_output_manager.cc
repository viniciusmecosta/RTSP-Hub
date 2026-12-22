// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "video_output_manager.h"

#include <algorithm>

namespace {
using flutter::EncodableMap;
using flutter::EncodableValue;

EncodableMap EncodeTiming(const VideoTiming& timing) {
  return {
      {EncodableValue("count"), EncodableValue(timing.count)},
      {EncodableValue("sum_us"), EncodableValue(timing.sum_us)},
      {EncodableValue("max_us"), EncodableValue(timing.max_us)},
      {EncodableValue("p95_us"), EncodableValue(timing.P95Us())},
  };
}

EncodableMap EncodeOutput(int64_t id, const VideoOutputStats& stats) {
  return {
      {EncodableValue("output_id"), EncodableValue(id)},
      {EncodableValue("renderer"), EncodableValue(stats.renderer)},
      {EncodableValue("angle_fallback"), EncodableValue(stats.angle_fallback)},
      {EncodableValue("angle_partial"), EncodableValue(stats.angle_partial)},
      {EncodableValue("destroying"), EncodableValue(stats.destroying)},
      {EncodableValue("destroy_without_texture"),
       EncodableValue(stats.destroy_without_texture)},
      {EncodableValue("closed"), EncodableValue(stats.closed)},
      {EncodableValue("skipped_render"), EncodableValue(stats.skipped_render)},
      {EncodableValue("skipped_release"), EncodableValue(stats.skipped_release)},
      {EncodableValue("enqueued"), EncodableValue(stats.enqueued)},
      {EncodableValue("queue_depth_max"), EncodableValue(stats.queue_depth_max)},
      {EncodableValue("queue"), EncodableValue(EncodeTiming(stats.queue))},
      {EncodableValue("resize"), EncodableValue(EncodeTiming(stats.resize))},
      {EncodableValue("render"), EncodableValue(EncodeTiming(stats.render))},
      {EncodableValue("gl_finish"), EncodableValue(EncodeTiming(stats.gl_finish))},
      {EncodableValue("draw_wait"), EncodableValue(EncodeTiming(stats.draw_wait))},
      {EncodableValue("read_wait"), EncodableValue(EncodeTiming(stats.read_wait))},
      {EncodableValue("copy"), EncodableValue(EncodeTiming(stats.copy))},
      {EncodableValue("flush"), EncodableValue(EncodeTiming(stats.flush))},
  };
}
}

VideoOutputManager::VideoOutputManager(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar) {}

void VideoOutputManager::Create(
    int64_t handle,
    VideoOutputConfiguration configuration,
    std::function<void(int64_t, int64_t, int64_t)> texture_update_callback) {
  if (!configuration.queue_mode.has_value()) {
    configuration.queue_mode = queue_mode_.load(std::memory_order_relaxed);
  }
  {
    std::lock_guard<std::mutex> lock(states_mutex_);
    ++pending_creates_[handle];
    pending_sizes_.erase(handle);
  }
  std::thread([=]() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (video_outputs_.find(handle) == video_outputs_.end()) {
      auto instance = std::make_unique<VideoOutput>(
          handle, configuration, registrar_, thread_pool_.get(),
          RegisterDiagnostics(), frame_pacer_);
      instance->SetTextureUpdateCallback(texture_update_callback);
      auto state = instance->callback_state();
      video_outputs_.insert(std::make_pair(handle, std::move(instance)));
      std::lock_guard<std::mutex> states_lock(states_mutex_);
      states_[handle] = state;
      auto pending = pending_sizes_.find(handle);
      if (pending != pending_sizes_.end()) {
        state->SetSize(pending->second.width, pending->second.height);
        pending_sizes_.erase(pending);
      }
      auto creating = pending_creates_.find(handle);
      if (creating != pending_creates_.end() && --creating->second <= 0) {
        pending_creates_.erase(creating);
      }
    } else {
      std::lock_guard<std::mutex> states_lock(states_mutex_);
      auto creating = pending_creates_.find(handle);
      if (creating != pending_creates_.end() && --creating->second <= 0) {
        pending_creates_.erase(creating);
      }
    }
  }).detach();
}

void VideoOutputManager::SetSize(int64_t handle,
                                 std::optional<int64_t> width,
                                 std::optional<int64_t> height) {
  std::lock_guard<std::mutex> lock(states_mutex_);
  auto it = states_.find(handle);
  if (it != states_.end()) {
    it->second->SetSize(width, height);
    return;
  }
  if (pending_creates_.find(handle) != pending_creates_.end()) {
    pending_sizes_[handle] = PendingSize{width, height};
  }
}

void VideoOutputManager::Dispose(int64_t handle) {
  std::thread([=]() {
    std::lock_guard<std::mutex> lock(mutex_);
    {
      std::lock_guard<std::mutex> states_lock(states_mutex_);
      states_.erase(handle);
      pending_sizes_.erase(handle);
    }
    if (video_outputs_.find(handle) != video_outputs_.end()) {
      video_outputs_.erase(handle);
    }
  }).detach();
}

void VideoOutputManager::SetDiagnostics(bool enabled) {
  diagnostics_enabled_->store(enabled, std::memory_order_relaxed);
}

void VideoOutputManager::SetQueueMode(VideoOutputQueueMode mode) {
  queue_mode_.store(mode, std::memory_order_relaxed);
}

void VideoOutputManager::SetFramePacing(bool enabled) {
  frame_pacer_->SetEnabled(enabled);
}

VideoOutputQueueMode VideoOutputManager::queue_mode() const {
  return queue_mode_.load(std::memory_order_relaxed);
}

std::shared_ptr<VideoOutputDiagnostics>
VideoOutputManager::RegisterDiagnostics() {
  auto output = std::make_shared<VideoOutputDiagnostics>(
      ++next_output_id_, diagnostics_enabled_);
  std::lock_guard<std::mutex> lock(diagnostics_mutex_);
  if (!output->Enabled() || diagnostics_.size() >= 64) {
    diagnostics_.erase(
        std::remove_if(diagnostics_.begin(), diagnostics_.end(),
                       [](const auto& item) { return item.use_count() == 1; }),
        diagnostics_.end());
  }
  diagnostics_.push_back(output);
  return output;
}

flutter::EncodableList VideoOutputManager::ReadDiagnostics() {
  flutter::EncodableList result;
  if (!diagnostics_enabled_->load(std::memory_order_relaxed)) return result;
  std::unique_lock<std::mutex> lock(diagnostics_mutex_, std::try_to_lock);
  if (!lock) return result;
  for (auto it = diagnostics_.begin(); it != diagnostics_.end();) {
    auto stats = (*it)->TryRead();
    if (stats) {
      result.emplace_back(EncodeOutput((*it)->output_id, *stats));
    }
    if (stats && stats->closed) {
      it = diagnostics_.erase(it);
    } else {
      ++it;
    }
  }
  return result;
}

VideoOutputManager::~VideoOutputManager() {
  std::lock_guard<std::mutex> lock(mutex_);
  {
    std::lock_guard<std::mutex> states_lock(states_mutex_);
    states_.clear();
    pending_sizes_.clear();
    pending_creates_.clear();
  }
  // |VideoOutput| destructor will do the relevant cleanup.
  video_outputs_.clear();
  // This destructor is only called when the plugin is being destroyed i.e. the
  // application is being closed. So, doesn't really matter on the other hand.
}
