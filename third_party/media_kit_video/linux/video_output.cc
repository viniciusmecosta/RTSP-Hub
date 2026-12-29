// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "include/media_kit_video/video_output.h"
#include "include/media_kit_video/texture_gl.h"
#include "include/media_kit_video/texture_sw.h"
#include "video_output_size.h"

#include <epoxy/egl.h>
#include <epoxy/glx.h>
#include <gdk/gdkwayland.h>
#include <gdk/gdkx.h>

#include <chrono>
#include <new>

struct _VideoOutput {
  GObject parent_instance;
  TextureGL* texture_gl;
  EGLDisplay egl_display; /* EGL display for mpv rendering (shared with flutter). */
  EGLContext egl_context; /* Isolated EGL context (non-shared). */
  EGLSurface egl_surface; /* Place holder surface for activating egl context */
  guint8* pixel_buffer;
  TextureSW* texture_sw;
  GMutex mutex; /* Only used in S/W rendering. */
  mpv_handle* handle;
  mpv_render_context* render_context;
  std::atomic<uint64_t> fixed_size;
  VideoOutputConfiguration configuration;
  TextureUpdateCallback texture_update_callback;
  gpointer texture_update_callback_context;
  FlTextureRegistrar* texture_registrar;
  std::atomic<bool> destroyed;
  std::shared_ptr<VideoOutputDiagnostics>* diagnostics;
  std::shared_ptr<LinuxFramePacer>* pacer;
};

G_DEFINE_TYPE(VideoOutput, video_output, G_TYPE_OBJECT)

static void video_output_mark_frame_available(VideoOutput* self) {
  if (self->destroyed) {
    return;
  }
  FlTexture* texture = self->texture_gl ? FL_TEXTURE(self->texture_gl)
                                        : FL_TEXTURE(self->texture_sw);
  fl_texture_registrar_mark_texture_frame_available(self->texture_registrar,
                                                    texture);
}

static void video_output_present(VideoOutput* self) {
  if (!self->pacer || (*self->pacer)->OnFrame(self)) {
    video_output_mark_frame_available(self);
  }
}

static void video_output_mark_sources(
    const std::vector<FramePacerSource>& sources) {
  for (FramePacerSource source : sources) {
    video_output_mark_frame_available(reinterpret_cast<VideoOutput*>(source));
  }
}

void LinuxFramePacer::Stop() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    pacer_.SetEnabled(false);
    stopping_ = true;
  }
  wake_.notify_one();
  if (thread_.joinable()) {
    thread_.join();
  }
}

bool LinuxFramePacer::OnFrame(VideoOutput* output) {
  std::lock_guard<std::mutex> lock(mutex_);
  const int64_t now_us = g_get_monotonic_time();
  const FramePacerDecision decision =
      pacer_.OnFrame(reinterpret_cast<FramePacerSource>(output), now_us);
  if (decision.action == FramePacerAction::kArmTimer) {
    deadline_us_ = now_us + decision.delay_us;
    wake_.notify_one();
  }
  return decision.action == FramePacerAction::kMarkNow;
}

void LinuxFramePacer::Remove(VideoOutput* output) {
  std::lock_guard<std::mutex> lock(mutex_);
  pacer_.Remove(reinterpret_cast<FramePacerSource>(output));
}

void LinuxFramePacer::SetEnabled(bool enabled) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (stopping_) {
    return;
  }
  if (enabled && !thread_.joinable()) {
    thread_ = std::thread(&LinuxFramePacer::Run, this);
  }
  video_output_mark_sources(pacer_.SetEnabled(enabled));
}

void LinuxFramePacer::Run() {
  std::unique_lock<std::mutex> lock(mutex_);
  while (!stopping_) {
    if (deadline_us_ == kNoDeadline) {
      wake_.wait(lock);
      continue;
    }
    const int64_t remaining_us = deadline_us_ - g_get_monotonic_time();
    if (remaining_us > 0) {
      wake_.wait_for(lock, std::chrono::microseconds(remaining_us));
      continue;
    }
    deadline_us_ = kNoDeadline;
    video_output_mark_sources(pacer_.OnTimer(g_get_monotonic_time()));
  }
}

static void video_output_dispose(GObject* object) {
  VideoOutput* self = VIDEO_OUTPUT(object);
  self->destroyed = true;
  
  // Make sure that no more callbacks are invoked from mpv.
  if (self->render_context) {
    mpv_render_context_set_update_callback(self->render_context, NULL, NULL);
  }
  if (self->pacer) {
    (*self->pacer)->Remove(self);
  }

  // H/W
  if (self->texture_gl) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_gl));

    g_mutex_lock(&self->mutex);
    Display* glx_display = NULL;
    GLXDrawable glx_draw = 0, glx_read = 0;
    GLXContext glx_context = NULL;
    GdkDisplay* gdk_display = gdk_display_get_default();
    if (GDK_IS_X11_DISPLAY(gdk_display) &&
        epoxy_has_glx(gdk_x11_display_get_xdisplay(gdk_display))) {
      glx_context = glXGetCurrentContext();
      if (glx_context != NULL) {
        glx_display = glXGetCurrentDisplay();
        glx_draw = glXGetCurrentDrawable();
        glx_read = glXGetCurrentReadDrawable();
        glXMakeContextCurrent(glx_display, None, None, NULL);
      }
    }

    EGLDisplay current_display = eglGetCurrentDisplay();
    EGLContext current_context = eglGetCurrentContext();
    EGLSurface current_draw = eglGetCurrentSurface(EGL_DRAW);
    EGLSurface current_read = eglGetCurrentSurface(EGL_READ);

    if (self->egl_context != EGL_NO_CONTEXT) {
      eglMakeCurrent(self->egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                     self->egl_context);
    }
    if (self->render_context != NULL) {
      mpv_render_context_free(self->render_context);
      self->render_context = NULL;
    }
    g_object_unref(self->texture_gl);
    self->texture_gl = NULL;

    if (self->egl_context != EGL_NO_CONTEXT) {
      eglMakeCurrent(self->egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                     EGL_NO_CONTEXT);
      eglDestroyContext(self->egl_display, self->egl_context);
      self->egl_context = EGL_NO_CONTEXT;
    }
    if (current_context != EGL_NO_CONTEXT) {
      eglMakeCurrent(current_display, current_draw, current_read,
                     current_context);
    }
    if (glx_context != NULL) {
      glXMakeContextCurrent(glx_display, glx_draw, glx_read, glx_context);
    }
    g_mutex_unlock(&self->mutex);
  }
  // S/W
  if (self->texture_sw) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_sw));
    g_mutex_lock(&self->mutex);
    g_free(self->pixel_buffer);
    self->pixel_buffer = NULL;
    g_object_unref(self->texture_sw);
    self->texture_sw = NULL;
    if (self->render_context != NULL) {
      mpv_render_context_free(self->render_context);
      self->render_context = NULL;
    }
    g_mutex_unlock(&self->mutex);
  }
  
  G_OBJECT_CLASS(video_output_parent_class)->dispose(object);
}

static void video_output_finalize(GObject* object) {
  VideoOutput* self = VIDEO_OUTPUT(object);
  delete self->diagnostics;
  self->diagnostics = nullptr;
  delete self->pacer;
  self->pacer = nullptr;
  g_clear_object(&self->texture_registrar);
  g_mutex_clear(&self->mutex);
  G_OBJECT_CLASS(video_output_parent_class)->finalize(object);
}

static void video_output_class_init(VideoOutputClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = video_output_dispose;
  G_OBJECT_CLASS(klass)->finalize = video_output_finalize;
}

static void video_output_init(VideoOutput* self) {
  self->texture_gl = NULL;
  self->egl_display = EGL_NO_DISPLAY;
  self->egl_context = EGL_NO_CONTEXT;
  self->egl_surface = EGL_NO_SURFACE;
  self->texture_sw = NULL;
  self->pixel_buffer = NULL;
  self->handle = NULL;
  self->render_context = NULL;
  new (&self->fixed_size) std::atomic<uint64_t>(0);
  self->configuration = VideoOutputConfiguration{};
  self->texture_update_callback = NULL;
  self->texture_update_callback_context = NULL;
  self->texture_registrar = NULL;
  new (&self->destroyed) std::atomic<bool>(false);
  self->diagnostics = nullptr;
  self->pacer = nullptr;
  g_mutex_init(&self->mutex);
}

static EGLDisplay media_kit_platform_egl_display() {
  GdkDisplay* gdk_display = gdk_display_get_default();
  EGLDisplay display = EGL_NO_DISPLAY;
  if (GDK_IS_WAYLAND_DISPLAY(gdk_display)) {
    display = eglGetPlatformDisplayEXT(
        EGL_PLATFORM_WAYLAND_EXT,
        gdk_wayland_display_get_wl_display(gdk_display), NULL);
  } else if (GDK_IS_X11_DISPLAY(gdk_display)) {
    display = eglGetPlatformDisplayEXT(
        EGL_PLATFORM_X11_EXT, gdk_x11_display_get_xdisplay(gdk_display), NULL);
  }
  if (display == EGL_NO_DISPLAY) return EGL_NO_DISPLAY;
  EGLint major = 0, minor = 0;
  if (!eglInitialize(display, &major, &minor)) {
    g_printerr("media_kit: VideoOutput: eglInitialize failed: 0x%x\n", eglGetError());
    return EGL_NO_DISPLAY;
  }
  return display;
}

VideoOutput* video_output_new(
    FlTextureRegistrar* texture_registrar,
    FlView* view,
    gint64 handle,
    VideoOutputConfiguration configuration,
    std::shared_ptr<VideoOutputDiagnostics> diagnostics,
    std::shared_ptr<LinuxFramePacer> pacer) {
  VideoOutput* self = VIDEO_OUTPUT(g_object_new(video_output_get_type(), NULL));
  if (diagnostics) {
    self->diagnostics =
        new std::shared_ptr<VideoOutputDiagnostics>(std::move(diagnostics));
  }
  if (pacer) {
    self->pacer = new std::shared_ptr<LinuxFramePacer>(std::move(pacer));
  }
  self->texture_registrar =
      FL_TEXTURE_REGISTRAR(g_object_ref(texture_registrar));
  self->handle = (mpv_handle*)handle;
  self->fixed_size.store(
      PackVideoOutputSize({configuration.width, configuration.height}),
      std::memory_order_release);
  self->configuration = configuration;
#ifndef MPV_RENDER_API_TYPE_SW
  // MPV_RENDER_API_TYPE_SW must be available for S/W rendering.
  if (!self->configuration.enable_hardware_acceleration) {
    g_printerr("media_kit: VideoOutput: S/W rendering is not supported.\n");
  }
  self->configuration.enable_hardware_acceleration = TRUE;
#endif
  int untimed = 0;
  if (mpv_get_property(self->handle, "untimed", MPV_FORMAT_FLAG, &untimed) != 0 ||
      !untimed) {
    mpv_set_option_string(self->handle, "video-sync", "audio");
  }
  // Causes frame drops with `pulse` audio output. (SlotSun/dart_simple_live#42)
  // mpv_set_option_string(self->handle, "video-timing-offset", "0");
  gboolean hardware_acceleration_supported = FALSE;
  Display* glx_display = NULL;
  GLXDrawable glx_draw = 0, glx_read = 0;
  GLXContext glx_context = NULL;
  if (self->configuration.enable_hardware_acceleration &&
      GDK_IS_X11_DISPLAY(gdk_display_get_default()) &&
      epoxy_has_glx(gdk_x11_display_get_xdisplay(gdk_display_get_default())) &&
      eglGetCurrentContext() == EGL_NO_CONTEXT) {
    glx_context = glXGetCurrentContext();
    if (glx_context != NULL) {
      glx_display = glXGetCurrentDisplay();
      glx_draw = glXGetCurrentDrawable();
      glx_read = glXGetCurrentReadDrawable();
      glXMakeContextCurrent(glx_display, None, None, NULL);
    }
  }
  if (self->configuration.enable_hardware_acceleration) {
    // Get Flutter's current EGL display (DO NOT share context)
    EGLDisplay flutter_display = eglGetCurrentDisplay();
    EGLContext flutter_context = eglGetCurrentContext();
    EGLSurface flutter_draw_surface = eglGetCurrentSurface(EGL_DRAW);
    EGLSurface flutter_read_surface = eglGetCurrentSurface(EGL_READ);

    if (flutter_display == EGL_NO_DISPLAY) {
      flutter_display = media_kit_platform_egl_display();
    }

    if (flutter_display != EGL_NO_DISPLAY) {
      self->egl_display = flutter_display;
      
      // Bind OpenGL ES API (Flutter uses OpenGL ES on Linux)
      eglBindAPI(EGL_OPENGL_ES_API);
      
      // Query Flutter's EGL config and reuse it for compatibility
      EGLConfig config = NULL;
      EGLint config_id = 0;
      
      if (flutter_context == EGL_NO_CONTEXT) {
        EGLint attribs[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_NONE,
        };
        EGLint num_configs = 0;
        if (!eglChooseConfig(self->egl_display, attribs, &config, 1, &num_configs) ||
            num_configs < 1) {
          config = NULL;
        }
      } else if (eglQueryContext(self->egl_display, flutter_context, EGL_CONFIG_ID, &config_id)) {
        g_print("media_kit: VideoOutput: Flutter's EGL config ID: %d\n", config_id);
        
        // Get Flutter's exact config
        EGLint num_configs = 0;
        EGLint config_attribs[] = { EGL_CONFIG_ID, config_id, EGL_NONE };
        
        if (eglChooseConfig(self->egl_display, config_attribs, &config, 1, &num_configs) && num_configs > 0) {
          g_print("media_kit: VideoOutput: Using Flutter's EGL config.\n");
        } else {
          g_printerr("media_kit: VideoOutput: Failed to get Flutter's EGL config by ID.\n");
          config = NULL;
        }
      } else {
        g_printerr("media_kit: VideoOutput: Failed to query Flutter's EGL config ID.\n");
      }
      
      if (config != NULL) {        
        // Create an isolated EGL context (NOT shared with Flutter)
        // This prevents OpenGL state pollution and resource contention
        EGLint context_attribs[] = {
            EGL_CONTEXT_CLIENT_VERSION, 2,
            EGL_NONE,
        };
        
        self->egl_context = eglCreateContext(self->egl_display, config, 
                                             EGL_NO_CONTEXT, context_attribs);
        
        if (self->egl_context != EGL_NO_CONTEXT) {
          // Make our isolated context current for initialization (surfaceless)
          if (eglMakeCurrent(self->egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE, self->egl_context)) {
            // Create texture with our isolated context
            self->texture_gl = texture_gl_new(self);
            if (self->diagnostics) {
              (*self->diagnostics)->SetTextureId((gint64)self->texture_gl);
            }
            
            if (fl_texture_registrar_register_texture(
                    texture_registrar, FL_TEXTURE(self->texture_gl))) {
              // Initialize mpv with our isolated EGL context
              mpv_opengl_init_params gl_init_params{
                  [](auto, auto name) {
                    return (void*)eglGetProcAddress(name);
                  },
                  NULL,
              };
              
              mpv_render_param params[] = {
                  {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_OPENGL},
                  {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, (void*)&gl_init_params},
                  {MPV_RENDER_PARAM_INVALID, (void*)0},
                  {MPV_RENDER_PARAM_INVALID, (void*)0},
              };
              
              // VAAPI acceleration requires passing X11/Wayland display
              GdkDisplay* display = gdk_display_get_default();
              if (GDK_IS_WAYLAND_DISPLAY(display)) {
                params[2].type = MPV_RENDER_PARAM_WL_DISPLAY;
                params[2].data = gdk_wayland_display_get_wl_display(display);
              } else if (GDK_IS_X11_DISPLAY(display)) {
                params[2].type = MPV_RENDER_PARAM_X11_DISPLAY;
                params[2].data = gdk_x11_display_get_xdisplay(display);
              }
              
              if (mpv_render_context_create(&self->render_context, self->handle, params) == 0) {
                mpv_render_context_set_update_callback(
                    self->render_context,
                    [](void* data) {
                      VideoOutput* self = (VideoOutput*)data;
                      if (self->destroyed) {
                        return;
                      }
                      if (self->diagnostics) {
                        (*self->diagnostics)->UpdateCallback();
                      }
                      video_output_present(self);
                    },
                    self);
                hardware_acceleration_supported = TRUE;
                if (self->diagnostics) {
                  (*self->diagnostics)->SetRenderer(VideoRenderer::kGl);
                }
                g_print("media_kit: VideoOutput: H/W rendering with isolated EGL context.\n");
              } else {
                g_printerr("media_kit: VideoOutput: Failed to create mpv_render_context.\n");
              }
            } else {
              g_printerr("media_kit: VideoOutput: Failed to register texture.\n");
            }
            
            // Restore Flutter's context
            eglMakeCurrent(flutter_display, flutter_draw_surface, flutter_read_surface, flutter_context);
          } else {
            g_printerr("media_kit: VideoOutput: Failed to make isolated EGL context current. Error: 0x%x\n", eglGetError());
          }
        } else {
          g_printerr("media_kit: VideoOutput: Failed to create isolated EGL context. Error: 0x%x\n", eglGetError());
        }
      } else {
        g_printerr("media_kit: VideoOutput: Could not obtain Flutter's EGL config.\n");
      }
    } else {
      g_printerr("media_kit: VideoOutput: EGL display or context is invalid.\n");
    }
  }
  if (glx_context != NULL) {
    glXMakeContextCurrent(glx_display, glx_draw, glx_read, glx_context);
  }
#ifdef MPV_RENDER_API_TYPE_SW
  if (!hardware_acceleration_supported) {
    g_printerr("media_kit: VideoOutput: S/W rendering.\n");
    // H/W rendering failed. Fallback to S/W rendering.
    self->pixel_buffer = g_new0(guint8, SW_RENDERING_PIXEL_BUFFER_SIZE);
    self->texture_gl = NULL;
    self->texture_sw = texture_sw_new(self);
    VideoOutputSize configured = UnpackVideoOutputSize(
        self->fixed_size.load(std::memory_order_acquire));
    video_output_set_size(self, configured.width, configured.height);
    if (self->diagnostics) {
      (*self->diagnostics)->SetTextureId((gint64)self->texture_sw);
      (*self->diagnostics)->SetRenderer(VideoRenderer::kSw);
    }
    if (fl_texture_registrar_register_texture(texture_registrar,
                                              FL_TEXTURE(self->texture_sw))) {
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, (void*)0},
      };
      if (mpv_render_context_create(&self->render_context, self->handle,
                                    params) == 0) {
        mpv_render_context_set_update_callback(
            self->render_context,
            [](void* data) {
              VideoOutput* output = (VideoOutput*)data;
              if (output->destroyed) {
                return;
              }
              if (output->diagnostics) {
                (*output->diagnostics)->UpdateCallback();
              }
              gdk_threads_add_idle(
                  [](gpointer data) -> gboolean {
                    VideoOutput* self = (VideoOutput*)data;
                    if (self->destroyed) {
                      return FALSE;
                    }
                    g_mutex_lock(&self->mutex);
                    bool rendered = false;
                    PopulateTrace trace;
                    if (self->diagnostics) {
                      trace = (*self->diagnostics)->BeginPopulate();
                    }
                    gint64 width = 0;
                    gint64 height = 0;
                    video_output_get_size(self, &width, &height);
                    if (width > 0 && height > 0) {
                      SoftwareRenderTarget target =
                          MakeSoftwareRenderTarget({width, height});
                      mpv_render_param params[]{
                          {MPV_RENDER_PARAM_SW_SIZE, target.size},
                          {MPV_RENDER_PARAM_SW_FORMAT, (void*)"rgb0"},
                          {MPV_RENDER_PARAM_SW_STRIDE, &target.stride},
                          {MPV_RENDER_PARAM_SW_POINTER, self->pixel_buffer},
                          {MPV_RENDER_PARAM_INVALID, (void*)0},
                      };
                      int64_t render_mark = trace.Mark();
                      mpv_render_context_render(self->render_context, params);
                      trace.RenderDone(render_mark);
                      rendered = true;
                    }
                    trace.End();
                    g_mutex_unlock(&self->mutex);
                    if (rendered) {
                      video_output_present(self);
                    }
                    return FALSE;
                  },
                  data);
            },
            self);
      }
    }
  }
#endif
  return self;
}

void video_output_set_texture_update_callback(
    VideoOutput* self,
    TextureUpdateCallback texture_update_callback,
    gpointer texture_update_callback_context) {
  self->texture_update_callback = texture_update_callback;
  self->texture_update_callback_context = texture_update_callback_context;
  // Notify initial dimensions as (1, 1) if |width| & |height| are 0 i.e.
  // texture & video frame size is based on playing file's resolution. This
  // will make sure that `Texture` widget on Flutter's widget tree is actually
  // mounted & |fl_texture_registrar_mark_texture_frame_available| actually
  // invokes the |TextureGL| or |TextureSW| callbacks. Otherwise it will be a
  // never ending deadlock where no video frames are ever rendered.
  gint64 texture_id = video_output_get_texture_id(self);
  VideoOutputSize fixed =
      UnpackVideoOutputSize(self->fixed_size.load(std::memory_order_acquire));
  if (fixed.width == 0 || fixed.height == 0) {
    self->texture_update_callback(texture_id, 1, 1,
                                  self->texture_update_callback_context);
  } else {
    self->texture_update_callback(texture_id, fixed.width, fixed.height,
                                  self->texture_update_callback_context);
  }
}

void video_output_set_size(VideoOutput* self, gint64 width, gint64 height) {
  // Ideally, a mutex should be used here & |video_output_get_width| +
  // |video_output_get_height|. However, that is throwing everything into a
  // deadlock. Flutter itself seems to have some synchronization mechanism in
  // rendering & platform channels AFAIK.

  VideoOutputSize size{width, height};
  // S/W
  if (self->texture_sw) {
    size = FitSoftwareSize(size, SW_RENDERING_MAX_WIDTH,
                           SW_RENDERING_MAX_HEIGHT);
  }
  self->fixed_size.store(PackVideoOutputSize(size), std::memory_order_release);
}

mpv_render_context* video_output_get_render_context(VideoOutput* self) {
  return self->render_context;
}

EGLDisplay video_output_get_egl_display(VideoOutput* self) {
  return self->egl_display;
}

EGLContext video_output_get_egl_context(VideoOutput* self) {
  return self->egl_context;
}

EGLSurface video_output_get_egl_surface(VideoOutput* self) {
  return self->egl_surface;
}

guint8* video_output_get_pixel_buffer(VideoOutput* self) {
  return self->pixel_buffer;
}

gint64 video_output_get_width(VideoOutput* self) {
  gint64 width = 0;
  gint64 height = 0;
  video_output_get_size(self, &width, &height);
  return width;
}

gint64 video_output_get_height(VideoOutput* self) {
  gint64 width = 0;
  gint64 height = 0;
  video_output_get_size(self, &width, &height);
  return height;
}

VideoOutputDiagnostics* video_output_get_diagnostics(VideoOutput* self) {
  return self->diagnostics ? self->diagnostics->get() : nullptr;
}

void video_output_query_display_size(VideoOutput* self,
                                     gint64* width,
                                     gint64* height) {
  if (self->diagnostics) {
    (*self->diagnostics)->SizeQuery(SizeQueryOrigin::kPopulate);
  }
  VideoOutputSize size = QueryDisplaySize<mpv_node>(
      VideoOutParamsFormats{MPV_FORMAT_NODE_MAP, MPV_FORMAT_INT64},
      [self](mpv_node* node) {
        return mpv_get_property(self->handle, "video-out-params",
                                MPV_FORMAT_NODE, node);
      },
      [](mpv_node* node) { mpv_free_node_contents(node); });
  *width = size.width;
  *height = size.height;
}

void video_output_get_size(VideoOutput* self, gint64* width, gint64* height) {
  VideoOutputSize size = ResolveVideoOutputSize(
      self->fixed_size.load(std::memory_order_acquire),
      self->texture_sw != NULL, SW_RENDERING_MAX_WIDTH,
      SW_RENDERING_MAX_HEIGHT, [self] {
        VideoOutputSize natural;
        video_output_query_display_size(self, &natural.width, &natural.height);
        return natural;
      });
  *width = size.width;
  *height = size.height;
}

gint64 video_output_get_texture_id(VideoOutput* self) {
  // H/W
  if (self->texture_gl) {
    return (gint64)self->texture_gl;
  }
  // S/W
  if (self->texture_sw) {
    return (gint64)self->texture_sw;
  }
  g_assert_not_reached();
  return -1;
}

void video_output_notify_texture_update(VideoOutput* self,
                                        gint64 width,
                                        gint64 height) {
  gint64 id = video_output_get_texture_id(self);
  gpointer context = self->texture_update_callback_context;
  if (self->texture_update_callback != NULL) {
    self->texture_update_callback(id, width, height, context);
  }
}

void video_output_lock(VideoOutput* self) {
  g_mutex_lock(&self->mutex);
}

void video_output_unlock(VideoOutput* self) {
  g_mutex_unlock(&self->mutex);
}

gboolean video_output_is_destroyed(VideoOutput* self) {
  return self->destroyed.load(std::memory_order_acquire) ? TRUE : FALSE;
}
