// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#ifndef VIDEO_OUTPUT_H_
#define VIDEO_OUTPUT_H_

#include <optional>

#include <client.h>
#include <render.h>
#include <render_gl.h>

#include <atomic>
#include <chrono>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include "../common/cpp/frame_pacer.h"
#include "angle_surface_manager.h"
#include "thread_pool.h"
#include "video_output_size.h"

enum class VideoOutputQueueMode {
  kLegacy,
  kLatest,
};

typedef struct _VideoOutputConfiguration {
  std::optional<int64_t> width;
  std::optional<int64_t> height;
  bool enable_hardware_acceleration;
  std::optional<VideoOutputQueueMode> queue_mode;

  _VideoOutputConfiguration(
      std::optional<int64_t> width = std::nullopt,
      std::optional<int64_t> height = std::nullopt,
      bool enable_hardware_acceleration = true,
      std::optional<VideoOutputQueueMode> queue_mode = std::nullopt)
      : width(width),
        height(height),
        enable_hardware_acceleration(enable_hardware_acceleration),
        queue_mode(queue_mode) {}
} VideoOutputConfiguration;

class WindowsFramePacer {
 public:
  WindowsFramePacer();
  ~WindowsFramePacer();
  WindowsFramePacer(const WindowsFramePacer&) = delete;
  WindowsFramePacer& operator=(const WindowsFramePacer&) = delete;

  bool enabled() const { return enabled_.load(std::memory_order_acquire); }
  bool OnFrame(FramePacerSource source, std::function<void()> deliver);
  void Remove(FramePacerSource source);
  void SetEnabled(bool enabled);

 private:
  static void CALLBACK OnTimer(PTP_CALLBACK_INSTANCE instance,
                               PVOID context,
                               PTP_TIMER timer);
  static int64_t NowUs();
  void Deliver(const std::vector<FramePacerSource>& sources);

  SharedFramePacer pacer_;
  std::mutex targets_mutex_;
  std::unordered_map<FramePacerSource, std::function<void()>> targets_;
  PTP_TIMER timer_ = nullptr;
  std::atomic<bool> enabled_{false};
};

class VideoOutput {
 public:
  int64_t texture_id() const { return texture_id_; }
  int64_t width() const {
    // H/W
    if (surface_manager_ != nullptr && texture_id_) {
      return surface_manager_->width();
    }
    // S/W
    if (pixel_buffer_ != nullptr && texture_id_) {
      return pixel_buffer_textures_.at(texture_id_)->width;
    }
    return width_.value_or(1);
  }
  int64_t height() const {
    // H/W
    if (surface_manager_ != nullptr && texture_id_) {
      return surface_manager_->height();
    }
    // S/W
    if (pixel_buffer_ != nullptr && texture_id_) {
      return pixel_buffer_textures_.at(texture_id_)->height;
    }
    return height_.value_or(1);
  }

  VideoOutput(int64_t handle,
              VideoOutputConfiguration configuration,
              flutter::PluginRegistrarWindows* registrar,
              ThreadPool* thread_pool_ref,
              std::shared_ptr<VideoOutputDiagnostics> diagnostics,
              std::shared_ptr<WindowsFramePacer> frame_pacer);

  ~VideoOutput();

  void SetTextureUpdateCallback(
      std::function<void(int64_t, int64_t, int64_t)> callback);

  void SetSize(std::optional<int64_t> width, std::optional<int64_t> height);

 private:
  friend class VideoOutputManager;

  struct CallbackState : public std::enable_shared_from_this<CallbackState> {
    struct PendingSize {
      std::optional<int64_t> width;
      std::optional<int64_t> height;
    };

    CallbackState(VideoOutput* output,
                  ThreadPool* thread_pool,
                  std::shared_ptr<VideoOutputDiagnostics> metrics,
                  VideoOutputQueueMode mode)
        : owner(output),
          pool(thread_pool),
          diagnostics(std::move(metrics)),
          queue_mode(mode) {}

    void NotifyRender();
    void EnqueueLatestLocked();
    void EnqueueLegacyLocked();
    void ExecuteLatestRender();
    void ExecuteLegacyResize();
    void ExecuteLegacyRender();
    void EnqueuePacedMark();
    void ExecutePacedMark();
    VideoOutput* ActiveOwner();
    void SetSize(std::optional<int64_t> width, std::optional<int64_t> height);
    void ExecutePendingSize();
    void Cancel();

    std::atomic<VideoOutput*> owner;
    ThreadPool* pool;
    std::shared_ptr<VideoOutputDiagnostics> diagnostics;
    VideoOutputQueueMode queue_mode;
    std::mutex state_mutex;
    bool cancelled = false;
    bool render_scheduled = false;
    bool render_dirty = false;
    bool has_pending_size = false;
    bool size_scheduled = false;
    PendingSize pending_size{};
    std::mutex textures_mutex;
  };

  std::shared_ptr<CallbackState> callback_state() const { return callbacks_; }

  void ConsumePendingSize();

  void Render(VideoOutputDiagnostics* diagnostics);

  void PresentFrame();

  void MarkFrameAvailable();

  void CheckAndResize();

  void Resize(int64_t required_width, int64_t required_height);

  VideoOutputSize GetVideoSize();

  std::optional<int64_t> height_ = std::nullopt;
  std::optional<int64_t> width_ = std::nullopt;
  VideoOutputConfiguration configuration_ = VideoOutputConfiguration{};

  mpv_handle* handle_ = nullptr;
  mpv_render_context* render_context_ = nullptr;
  int64_t texture_id_ = 0;
  flutter::PluginRegistrarWindows* registrar_ = nullptr;
  ThreadPool* thread_pool_ref_ = nullptr;
  // For preventing any asynchronous operations (primarily texture objects
  // deletion after unregister in |Resize|) access this object after
  // destruction.
  std::shared_ptr<CallbackState> callbacks_;
  std::shared_ptr<WindowsFramePacer> frame_pacer_;

  std::unordered_map<int64_t, std::unique_ptr<flutter::TextureVariant>>
      texture_variants_ = {};

  // H/W rendering.

  std::unique_ptr<ANGLESurfaceManager> surface_manager_ = nullptr;
  std::unordered_map<int64_t,
                     std::unique_ptr<FlutterDesktopGpuSurfaceDescriptor>>
      textures_ = {};

  // S/W rendering.

  std::unique_ptr<uint8_t[]> pixel_buffer_ = nullptr;
  std::unordered_map<int64_t, std::unique_ptr<FlutterDesktopPixelBuffer>>
      pixel_buffer_textures_ = {};

  // Public notifier. This is called when a new texture is registered & texture
  // ID is changed. Only happens when video output resolution changes.
  std::function<void(int64_t, int64_t, int64_t)> texture_update_callback_ =
      [](int64_t, int64_t, int64_t) {};
};

#endif  // VIDEO_OUTPUT_H_
