// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "video_output.h"

#include <algorithm>

// Limit the frame size to 1080p in software rendering.
// This is for performance reasons & to avoid allocating too much memory.
#define SW_RENDERING_MAX_WIDTH 1920
#define SW_RENDERING_MAX_HEIGHT 1080
#define SW_RENDERING_PIXEL_BUFFER_SIZE \
  (SW_RENDERING_MAX_WIDTH) * (SW_RENDERING_MAX_HEIGHT) * (4)

WindowsFramePacer::WindowsFramePacer() {
  timer_ = ::CreateThreadpoolTimer(&WindowsFramePacer::OnTimer, this, nullptr);
}

WindowsFramePacer::~WindowsFramePacer() {
  if (timer_) {
    pacer_.SetEnabled(false);
    ::SetThreadpoolTimer(timer_, nullptr, 0, 0);
    ::WaitForThreadpoolTimerCallbacks(timer_, TRUE);
    ::CloseThreadpoolTimer(timer_);
  }
}

bool WindowsFramePacer::OnFrame(FramePacerSource source,
                                std::function<void()> deliver) {
  {
    std::lock_guard<std::mutex> lock(targets_mutex_);
    targets_[source] = std::move(deliver);
  }
  return pacer_.OnFrame(source, NowUs(), [this](int64_t delay_us) {
    ULARGE_INTEGER due{};
    due.QuadPart = static_cast<ULONGLONG>(-(delay_us * 10));
    FILETIME time{};
    time.dwLowDateTime = due.LowPart;
    time.dwHighDateTime = due.HighPart;
    ::SetThreadpoolTimer(timer_, &time, 0, 0);
  });
}

void WindowsFramePacer::Remove(FramePacerSource source) {
  pacer_.Remove(source);
  std::lock_guard<std::mutex> lock(targets_mutex_);
  targets_.erase(source);
}

void WindowsFramePacer::SetEnabled(bool enabled) {
  const bool active = enabled && timer_ != nullptr;
  enabled_.store(active, std::memory_order_release);
  Deliver(pacer_.SetEnabled(active));
}

void CALLBACK WindowsFramePacer::OnTimer(PTP_CALLBACK_INSTANCE,
                                         PVOID context,
                                         PTP_TIMER) {
  auto* self = static_cast<WindowsFramePacer*>(context);
  try {
    self->Deliver(self->pacer_.OnTimer(NowUs(), [] {}));
  } catch (...) {
  }
}

int64_t WindowsFramePacer::NowUs() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

void WindowsFramePacer::Deliver(const std::vector<FramePacerSource>& sources) {
  std::vector<std::function<void()>> ready;
  {
    std::lock_guard<std::mutex> lock(targets_mutex_);
    for (FramePacerSource source : sources) {
      auto target = targets_.find(source);
      if (target != targets_.end()) {
        ready.push_back(target->second);
      }
    }
  }
  for (const auto& deliver : ready) {
    deliver();
  }
}

VideoOutput::VideoOutput(int64_t handle,
                         VideoOutputConfiguration configuration,
                         flutter::PluginRegistrarWindows* registrar,
                         ThreadPool* thread_pool_ref,
                         std::shared_ptr<VideoOutputDiagnostics> diagnostics,
                         std::shared_ptr<WindowsFramePacer> frame_pacer)
    : handle_(reinterpret_cast<mpv_handle*>(handle)),
      width_(configuration.width),
      height_(configuration.height),
      configuration_(configuration),
      registrar_(registrar),
      thread_pool_ref_(thread_pool_ref),
      callbacks_(std::make_shared<CallbackState>(
          this,
          thread_pool_ref,
          std::move(diagnostics),
          configuration.queue_mode.value_or(VideoOutputQueueMode::kLegacy))),
      frame_pacer_(std::move(frame_pacer)) {
  // The constructor must be invoked through the thread pool, because
  // |ANGLESurfaceManager| & libmpv render context creation can conflict with
  // the existing |Render| or |Resize| calls from another |VideoOutput|
  // instances (which will result in access violation).
  auto future = thread_pool_ref_->Post([&]() {
    mpv_set_option_string(handle_, "video-sync", "audio");
    mpv_set_option_string(handle_, "video-timing-offset", "0");
    // First try to initialize video playback with hardware acceleration &
    // |ANGLESurfaceManager|, use S/W API as fallback.
    auto is_hardware_acceleration_enabled = false;
    // Attempt to use H/W rendering.
    if (configuration.enable_hardware_acceleration) {
      try {
        // OpenGL context needs to be set before |mpv_render_context_create|.
        surface_manager_ = std::make_unique<ANGLESurfaceManager>(
            static_cast<int32_t>(width_.value_or(1)),
            static_cast<int32_t>(height_.value_or(1)));
        surface_manager_->MakeCurrent(true);
        mpv_opengl_init_params gl_init_params{
            [](auto, auto name) {
              return reinterpret_cast<void*>(eglGetProcAddress(name));
            },
            nullptr,
        };
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
            {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init_params},
            {MPV_RENDER_PARAM_INVALID, nullptr},
        };
        // Create render context.
        if (mpv_render_context_create(&render_context_, handle_, params) == 0) {
          Resize(width_.value_or(1), height_.value_or(1));
          mpv_render_context_set_update_callback(
              render_context_,
              [](void* context) {
                // Notify Flutter that a new frame is available. The actual
                // rendering will take place in the |Render| method, which will
                // be called by Flutter on the render thread.
                auto that = static_cast<CallbackState*>(context);
                that->NotifyRender();
              },
              callbacks_.get());
          // Set flag to true, indicating that H/W rendering is supported.
          is_hardware_acceleration_enabled = true;
          callbacks_->diagnostics->Update(
              [](auto& stats) { stats.renderer = "hardware"; });
          std::cout << "media_kit: VideoOutput: Using H/W rendering."
                    << std::endl;
        }
      } catch (...) {
        // Do nothing.
        // Likely received an |std::runtime_error| from |ANGLESurfaceManager|,
        // which indicates that H/W rendering is not supported.
      }
    }
    if (!is_hardware_acceleration_enabled) {
      callbacks_->diagnostics->Update([&](auto& stats) {
        stats.angle_fallback = configuration.enable_hardware_acceleration;
        stats.angle_partial = surface_manager_ != nullptr;
      });
      surface_manager_.reset(nullptr);
      std::cout << "media_kit: VideoOutput: Using S/W rendering." << std::endl;
      // Allocate a "large enough" buffer ahead of time.
      pixel_buffer_ =
          std::make_unique<uint8_t[]>(SW_RENDERING_PIXEL_BUFFER_SIZE);
      auto initial = FitSoftwareVideoOutputSize(
          {width_.value_or(1), height_.value_or(1)}, SW_RENDERING_MAX_WIDTH,
          SW_RENDERING_MAX_HEIGHT);
      Resize(initial.width, initial.height);
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      if (mpv_render_context_create(&render_context_, handle_, params) == 0) {
        callbacks_->diagnostics->Update(
            [](auto& stats) { stats.renderer = "software"; });
        mpv_render_context_set_update_callback(
            render_context_,
            [](void* context) {
              // Notify Flutter that a new frame is available. The actual
              // rendering will take place in the |Render| method, which will be
              // called by Flutter on the render thread.
              auto that = static_cast<CallbackState*>(context);
              that->NotifyRender();
            },
            callbacks_.get());
      }
    }
  });
  future.wait();
}

VideoOutput::~VideoOutput() {
  callbacks_->Cancel();
  callbacks_->diagnostics->Update([](auto& stats) { stats.destroying = true; });
  int64_t texture_id = 0;
  thread_pool_ref_
      ->Post([&]() {
        std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
        texture_id = texture_id_;
        texture_id_ = 0;
        frame_pacer_->Remove(
            reinterpret_cast<FramePacerSource>(callbacks_.get()));
      })
      .wait();
  auto promise = std::promise<void>();
  auto release = [&]() {
    std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
    texture_variants_.clear();
    // H/W
    textures_.clear();
    // S/W
    pixel_buffer_textures_.clear();
    // Free (call destructor) |ANGLESurfaceManager| through the thread
    // pool. This will ensure synchronized EGL or ANGLE usage & won't
    // conflict with |Render| or |CheckAndResize| of other
    // |VideoOutput|s.
    surface_manager_.reset(nullptr);
    promise.set_value();
  };
  if (texture_id) {
    registrar_->texture_registrar()->UnregisterTexture(
        texture_id, [&, texture_id]() {
          // Add one more task into the thread pool queue & exit the destructor
          // only when it gets executed. This will ensure that all the tasks
          // posted to the thread pool i.e. render or resize before this are
          // executed (and won't reference the dead object anymore), most
          // notably |CheckAndResize| & |Render|.
          auto future = thread_pool_ref_->Post([&, id = texture_id]() {
            std::cout << "media_kit: VideoOutput: Free Texture: " << id
                      << std::endl;
            std::cout << "VideoOutput::~VideoOutput: "
                      << reinterpret_cast<int64_t>(handle_) << std::endl;
            release();
          });
        });
  } else {
    callbacks_->diagnostics->Update(
        [](auto& stats) { stats.destroy_without_texture = true; });
    thread_pool_ref_->Post(release);
  }

  promise.get_future().wait();

  thread_pool_ref_->Post([render_context = render_context_,
                          callbacks = callbacks_]() {
    mpv_render_context_free(render_context);
    callbacks->diagnostics->Update([](auto& stats) { stats.closed = true; });
  });
}

void VideoOutput::CallbackState::Cancel() {
  std::lock_guard<std::mutex> lock(state_mutex);
  cancelled = true;
  owner.store(nullptr, std::memory_order_release);
  pool = nullptr;
  render_dirty = false;
  has_pending_size = false;
}

void VideoOutput::CallbackState::SetSize(std::optional<int64_t> width,
                                         std::optional<int64_t> height) {
  std::lock_guard<std::mutex> lock(state_mutex);
  if (cancelled || !owner.load(std::memory_order_relaxed) || !pool) {
    return;
  }
  pending_size = PendingSize{width, height};
  has_pending_size = true;
  if (size_scheduled) {
    return;
  }
  size_scheduled = true;
  try {
    auto self = shared_from_this();
    pool->Post([self = std::move(self)] { self->ExecutePendingSize(); });
  } catch (...) {
    size_scheduled = false;
  }
}

void VideoOutput::CallbackState::ExecutePendingSize() {
  VideoOutput* output = nullptr;
  PendingSize size{};
  {
    std::lock_guard<std::mutex> lock(state_mutex);
    size_scheduled = false;
    if (cancelled || !has_pending_size) {
      return;
    }
    output = owner.load(std::memory_order_relaxed);
    if (!output) {
      return;
    }
    size = pending_size;
    has_pending_size = false;
  }
  output->width_ = size.width;
  output->height_ = size.height;
}

void VideoOutput::CallbackState::NotifyRender() {
  std::lock_guard<std::mutex> lock(state_mutex);
  if (cancelled || !owner.load(std::memory_order_relaxed) || !pool) {
    if (diagnostics->Enabled()) {
      diagnostics->Update([](auto& stats) { ++stats.skipped_render; });
    }
    return;
  }
  if (queue_mode == VideoOutputQueueMode::kLegacy) {
    EnqueueLegacyLocked();
    return;
  }
  if (render_scheduled) {
    render_dirty = true;
    return;
  }
  render_scheduled = true;
  render_dirty = false;
  EnqueueLatestLocked();
}

void VideoOutput::CallbackState::EnqueueLatestLocked() {
  if (!pool) {
    render_scheduled = false;
    return;
  }
  auto self = shared_from_this();
  try {
    if (diagnostics->Enabled()) {
      pool->PostMeasured(diagnostics, [self = std::move(self)] {
        self->ExecuteLatestRender();
      });
      return;
    }
    pool->Post([self = std::move(self)] { self->ExecuteLatestRender(); });
  } catch (...) {
    render_scheduled = false;
  }
}

void VideoOutput::CallbackState::EnqueueLegacyLocked() {
  if (!pool) {
    return;
  }
  auto self = shared_from_this();
  try {
    if (diagnostics->Enabled()) {
      pool->PostMeasured(diagnostics, [self] { self->ExecuteLegacyResize(); });
      pool->PostMeasured(diagnostics, [self] { self->ExecuteLegacyRender(); });
      return;
    }
    pool->Post([self] { self->ExecuteLegacyResize(); });
    pool->Post([self] { self->ExecuteLegacyRender(); });
  } catch (...) {
  }
}

void VideoOutput::CallbackState::EnqueuePacedMark() {
  std::lock_guard<std::mutex> lock(state_mutex);
  if (cancelled || !pool) {
    return;
  }
  auto self = shared_from_this();
  try {
    pool->Post([self = std::move(self)] { self->ExecutePacedMark(); });
  } catch (...) {
  }
}

void VideoOutput::CallbackState::ExecutePacedMark() {
  auto* output = ActiveOwner();
  if (!output) {
    return;
  }
  output->MarkFrameAvailable();
}

VideoOutput* VideoOutput::CallbackState::ActiveOwner() {
  std::lock_guard<std::mutex> lock(state_mutex);
  if (cancelled) {
    return nullptr;
  }
  return owner.load(std::memory_order_relaxed);
}

void VideoOutput::CallbackState::ExecuteLatestRender() {
  VideoOutput* output = nullptr;
  {
    std::lock_guard<std::mutex> lock(state_mutex);
    if (cancelled) {
      render_scheduled = false;
      render_dirty = false;
      return;
    }
    output = owner.load(std::memory_order_relaxed);
    if (!output) {
      render_scheduled = false;
      render_dirty = false;
      return;
    }
    render_dirty = false;
  }

  try {
    output->CheckAndResize();
    if (owner.load(std::memory_order_acquire) != nullptr) {
      output->Render(diagnostics->Enabled() ? diagnostics.get() : nullptr);
    }
  } catch (...) {
  }

  std::lock_guard<std::mutex> lock(state_mutex);
  if (cancelled || !owner.load(std::memory_order_relaxed)) {
    render_scheduled = false;
    render_dirty = false;
    return;
  }
  if (render_dirty) {
    render_dirty = false;
    EnqueueLatestLocked();
    return;
  }
  render_scheduled = false;
}

void VideoOutput::CallbackState::ExecuteLegacyResize() {
  auto* output = ActiveOwner();
  if (!output) {
    return;
  }
  output->CheckAndResize();
}

void VideoOutput::CallbackState::ExecuteLegacyRender() {
  auto* output = ActiveOwner();
  if (!output) {
    return;
  }
  output->Render(diagnostics->Enabled() ? diagnostics.get() : nullptr);
}

void VideoOutput::Render(VideoOutputDiagnostics* diagnostics) {
  if (texture_id_) {
    // H/W
    if (surface_manager_ != nullptr) {
      surface_manager_->Draw(diagnostics, [&]() {
        mpv_opengl_fbo fbo{
            0,
            surface_manager_->width(),
            surface_manager_->height(),
            0,
        };
        mpv_render_param params[]{
            {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
            {MPV_RENDER_PARAM_INVALID, nullptr},
        };
        VideoOutputDiagnostics::Timer render(diagnostics,
                                             &VideoOutputStats::render);
        mpv_render_context_render(render_context_, params);
      });
    }
    // S/W
    if (pixel_buffer_ != nullptr) {
      auto* texture = pixel_buffer_textures_.at(texture_id_).get();
      VideoOutputSize frame{static_cast<int64_t>(texture->width),
                            static_cast<int64_t>(texture->height)};
      if (!SoftwareVideoOutputFits(frame, SW_RENDERING_PIXEL_BUFFER_SIZE)) {
        return;
      }
      int size[]{
          static_cast<int>(frame.width),
          static_cast<int>(frame.height),
      };
      size_t pitch = SoftwareVideoOutputStride(frame);
      mpv_render_param params[]{
          {MPV_RENDER_PARAM_SW_SIZE, size},
          {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
          {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
          {MPV_RENDER_PARAM_SW_POINTER, pixel_buffer_.get()},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      VideoOutputDiagnostics::Timer render(diagnostics, &VideoOutputStats::render);
      mpv_render_context_render(render_context_, params);
    }
    PresentFrame();
  }
}

void VideoOutput::PresentFrame() {
  if (!frame_pacer_->enabled()) {
    MarkFrameAvailable();
    return;
  }
  std::weak_ptr<CallbackState> state = callbacks_;
  if (frame_pacer_->OnFrame(
          reinterpret_cast<FramePacerSource>(callbacks_.get()), [state] {
            if (auto active = state.lock()) {
              active->EnqueuePacedMark();
            }
          })) {
    MarkFrameAvailable();
  }
}

void VideoOutput::MarkFrameAvailable() {
  if (texture_id_) {
    try {
      // Notify Flutter that a new frame is available.
      registrar_->texture_registrar()->MarkTextureFrameAvailable(texture_id_);
    } catch (...) {
      // Prevent any redundant exceptions if the texture is unregistered etc.
    }
  }
}

void VideoOutput::SetTextureUpdateCallback(
    std::function<void(int64_t, int64_t, int64_t)> callback) {
  texture_update_callback_ = callback;
  auto size = GetVideoSize();
  texture_update_callback_(texture_id_, size.width, size.height);
}

void VideoOutput::SetSize(std::optional<int64_t> width,
                          std::optional<int64_t> height) {
  callbacks_->SetSize(width, height);
}

void VideoOutput::ConsumePendingSize() {
  CallbackState::PendingSize size{};
  {
    std::lock_guard<std::mutex> lock(callbacks_->state_mutex);
    if (callbacks_->cancelled || !callbacks_->has_pending_size) {
      return;
    }
    size = callbacks_->pending_size;
    callbacks_->has_pending_size = false;
  }
  width_ = size.width;
  height_ = size.height;
}

void VideoOutput::CheckAndResize() {
  if (!callbacks_->owner.load(std::memory_order_acquire)) {
    return;
  }
  ConsumePendingSize();
  // Check if a new texture with different dimensions is needed.
  auto required = GetVideoSize();
  auto required_width = required.width, required_height = required.height;
  if (required_width < 1 || required_height < 1) {
    // Invalid.
    return;
  }
  int64_t current_width = -1, current_height = -1;
  if (surface_manager_ != nullptr) {
    current_width = surface_manager_->width();
    current_height = surface_manager_->height();
  }
  if (pixel_buffer_ != nullptr) {
    current_width = pixel_buffer_textures_.at(texture_id_)->width;
    current_height = pixel_buffer_textures_.at(texture_id_)->height;
  }
  // Currently rendered video output dimensions.
  // Either H/W or S/W rendered.
  assert(current_width > 0);
  assert(current_height > 0);
  if (required_width == current_width && required_height == current_height) {
    // No creation of new texture required.
    return;
  }
  Resize(required_width, required_height);
}

void VideoOutput::Resize(int64_t required_width, int64_t required_height) {
  auto* diagnostics = callbacks_->diagnostics.get();
  VideoOutputDiagnostics::Timer resize(
      diagnostics->Enabled() ? diagnostics : nullptr, &VideoOutputStats::resize);
  std::cout << required_width << " " << required_height << std::endl;
  // Unregister previously registered texture & delete underlying objects.
  if (texture_id_) {
    registrar_->texture_registrar()->UnregisterTexture(
        texture_id_, [&, id = texture_id_, callbacks = callbacks_]() {
          if (id) {
            std::cout << "media_kit: VideoOutput: Free Texture: " << id
                      << std::endl;
            std::lock_guard<std::mutex> lock(callbacks->textures_mutex);
            if (!callbacks->owner.load()) {
              if (callbacks->diagnostics->Enabled()) {
                callbacks->diagnostics->Update(
                    [](auto& stats) { ++stats.skipped_release; });
              }
              return;
            }
            if (texture_variants_.find(id) != texture_variants_.end()) {
              texture_variants_.erase(id);
            }
            // H/W
            if (textures_.find(id) != textures_.end()) {
              textures_.erase(id);
            }
            // S/W
            if (pixel_buffer_textures_.find(id) !=
                pixel_buffer_textures_.end()) {
              pixel_buffer_textures_.erase(id);
            }
          }
        });
    texture_id_ = 0;
  }
  // H/W
  if (surface_manager_ != nullptr) {
    // Destroy internal ID3D11Texture2D & EGLSurface & create new with updated
    // dimensions while preserving previous EGLDisplay & EGLContext.
    surface_manager_->SetSize(static_cast<int32_t>(required_width),
                              static_cast<int32_t>(required_height));
    auto texture = std::make_unique<FlutterDesktopGpuSurfaceDescriptor>();
    texture->struct_size = sizeof(FlutterDesktopGpuSurfaceDescriptor);
    texture->handle = surface_manager_->handle();
    texture->width = texture->visible_width = surface_manager_->width();
    texture->height = texture->visible_height = surface_manager_->height();
    texture->release_context = nullptr;
    texture->release_callback = [](void*) {};
    texture->format = kFlutterDesktopPixelFormatBGRA8888;
    auto texture_variant =
        std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
            kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle, [&](auto, auto) {
              std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
              if (texture_id_) {
                auto* metrics = callbacks_->diagnostics.get();
                surface_manager_->Read(metrics->Enabled() ? metrics : nullptr);
                return textures_.at(texture_id_).get();
              } else {
                return (FlutterDesktopGpuSurfaceDescriptor*)nullptr;
              }
            }));
    // Register new texture.
    texture_id_ =
        registrar_->texture_registrar()->RegisterTexture(texture_variant.get());
    std::cout << "media_kit: VideoOutput: Create Texture: " << texture_id_
              << std::endl;
    std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
    textures_.emplace(std::make_pair(texture_id_, std::move(texture)));
    texture_variants_.emplace(
        std::make_pair(texture_id_, std::move(texture_variant)));
    // Notify public texture update callback.
    texture_update_callback_(texture_id_, required_width, required_height);
  }
  // S/W
  if (pixel_buffer_ != nullptr) {
    auto pixel_buffer_texture = std::make_unique<FlutterDesktopPixelBuffer>();
    pixel_buffer_texture->buffer = pixel_buffer_.get();
    pixel_buffer_texture->width = required_width;
    pixel_buffer_texture->height = required_height;
    pixel_buffer_texture->release_context = nullptr;
    pixel_buffer_texture->release_callback = [](void*) {};
    auto texture_variant = std::make_unique<flutter::TextureVariant>(
        flutter::PixelBufferTexture([&](auto, auto) {
          std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
          if (texture_id_) {
            return pixel_buffer_textures_.at(texture_id_).get();
          } else {
            return (FlutterDesktopPixelBuffer*)nullptr;
          }
        }));
    // Register new texture.
    texture_id_ =
        registrar_->texture_registrar()->RegisterTexture(texture_variant.get());
    std::cout << "media_kit: VideoOutput: Create Texture: " << texture_id_
              << std::endl;
    std::lock_guard<std::mutex> lock(callbacks_->textures_mutex);
    pixel_buffer_textures_.emplace(
        std::make_pair(texture_id_, std::move(pixel_buffer_texture)));
    texture_variants_.emplace(
        std::make_pair(texture_id_, std::move(texture_variant)));
    // Notify public texture update callback.
    texture_update_callback_(texture_id_, required_width, required_height);
  }
}

VideoOutputSize VideoOutput::GetVideoSize() {
  // Fixed width.
  VideoOutputSize size{width_.value_or(0), height_.value_or(0)};
  if (!width_ || !height_) {
    // Video resolution dependent width.
    mpv_node params{};
    auto status =
        mpv_get_property(handle_, "video-out-params", MPV_FORMAT_NODE, &params);

    int64_t dw = 0, dh = 0, rotate = 0;
    if (status >= 0 && params.format == MPV_FORMAT_NODE_MAP) {
      for (int32_t i = 0; i < params.u.list->num; i++) {
        char* key = params.u.list->keys[i];
        auto value = params.u.list->values[i];
        if (value.format == MPV_FORMAT_INT64) {
          if (strcmp(key, "dw") == 0) {
            dw = value.u.int64;
          }
          if (strcmp(key, "dh") == 0) {
            dh = value.u.int64;
          }
          if (strcmp(key, "rotate") == 0) {
            rotate = value.u.int64;
          }
        }
      }
      mpv_free_node_contents(&params);
    }

    auto video = OrientVideoOutputSize(dw, dh, rotate);
    if (!width_) {
      size.width = video.width;
    }
    if (!height_) {
      size.height = video.height;
    }
  }

  if (pixel_buffer_ != nullptr) {
    // Make sure |width| & |height| fit between |SW_RENDERING_MAX_WIDTH| &
    // |SW_RENDERING_MAX_HEIGHT| while maintaining aspect-ratio.
    return FitSoftwareVideoOutputSize(size, SW_RENDERING_MAX_WIDTH,
                                      SW_RENDERING_MAX_HEIGHT);
  }

  return size;
}
