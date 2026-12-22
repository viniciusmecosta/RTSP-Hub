// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "include/media_kit_video/video_output_manager.h"

#include "video_output_diagnostics.h"

namespace {

class GlibMutex {
 public:
  GlibMutex() { g_mutex_init(&mutex_); }
  ~GlibMutex() { g_mutex_clear(&mutex_); }
  GlibMutex(const GlibMutex&) = delete;
  GlibMutex& operator=(const GlibMutex&) = delete;
  void lock() { g_mutex_lock(&mutex_); }
  bool try_lock() { return g_mutex_trylock(&mutex_); }
  void unlock() { g_mutex_unlock(&mutex_); }

 private:
  GMutex mutex_;
};

using Registry = BasicVideoDiagnosticsRegistry<GlibMutex>;

int64_t MonotonicMicros() { return g_get_monotonic_time(); }

}

struct _VideoOutputManager {
  GObject parent_instance;
  GHashTable* video_outputs;
  FlTextureRegistrar* texture_registrar;
  FlView* view;
  Registry* diagnostics;
  FlValue* last_diagnostics;
  std::shared_ptr<LinuxFramePacer>* pacer;
};

G_DEFINE_TYPE(VideoOutputManager, video_output_manager, G_TYPE_OBJECT)

static void video_output_manager_init(VideoOutputManager* self) {
  self->video_outputs = g_hash_table_new_full(g_direct_hash, g_direct_equal,
                                              nullptr, g_object_unref);
  self->diagnostics = new Registry(&MonotonicMicros);
  self->last_diagnostics = nullptr;
  self->pacer = new std::shared_ptr<LinuxFramePacer>(
      std::make_shared<LinuxFramePacer>());
}

static void video_output_manager_dispose(GObject* object) {
  VideoOutputManager* self = VIDEO_OUTPUT_MANAGER(object);
  g_hash_table_unref(self->video_outputs);
  self->video_outputs = nullptr;
  (*self->pacer)->Stop();
  delete self->pacer;
  self->pacer = nullptr;
  delete self->diagnostics;
  self->diagnostics = nullptr;
  g_clear_pointer(&self->last_diagnostics, fl_value_unref);
  G_OBJECT_CLASS(video_output_manager_parent_class)->dispose(object);
}

static void video_output_manager_class_init(VideoOutputManagerClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = video_output_manager_dispose;
}

VideoOutputManager* video_output_manager_new(
    FlTextureRegistrar* texture_registrar,
    FlView* view) {
  VideoOutputManager* video_output_manager = VIDEO_OUTPUT_MANAGER(
      g_object_new(video_output_manager_get_type(), nullptr));
  video_output_manager->texture_registrar = texture_registrar;
  video_output_manager->view = view;
  return video_output_manager;
}

void video_output_manager_create(VideoOutputManager* self,
                                 gint64 handle,
                                 VideoOutputConfiguration configuration,
                                 TextureUpdateCallback texture_update_callback,
                                 gpointer texture_update_callback_context) {
  if (!g_hash_table_contains(self->video_outputs, GINT_TO_POINTER(handle))) {
    g_autoptr(VideoOutput) video_output =
        video_output_new(self->texture_registrar, self->view, handle,
                         configuration, self->diagnostics->Add(), *self->pacer);
    video_output_set_texture_update_callback(
        video_output, texture_update_callback, texture_update_callback_context);
    g_hash_table_insert(self->video_outputs, GINT_TO_POINTER(handle),
                        g_object_ref(video_output));
  }
}

void video_output_manager_set_size(VideoOutputManager* self,
                                   gint64 handle,
                                   gint64 width,
                                   gint64 height) {
  if (g_hash_table_contains(self->video_outputs, GINT_TO_POINTER(handle))) {
    VideoOutput* video_output = VIDEO_OUTPUT(
        g_hash_table_lookup(self->video_outputs, GINT_TO_POINTER(handle)));
    video_output_set_size(video_output, width, height);
  }
}

void video_output_manager_dispose(VideoOutputManager* self, gint64 handle) {
  if (g_hash_table_contains(self->video_outputs, GINT_TO_POINTER(handle))) {
    VideoOutput* video_output = VIDEO_OUTPUT(
        g_hash_table_lookup(self->video_outputs, GINT_TO_POINTER(handle)));
    if (VideoOutputDiagnostics* diagnostics =
            video_output_get_diagnostics(video_output)) {
      self->diagnostics->Remove(diagnostics->id);
    }
    g_hash_table_remove(self->video_outputs, GINT_TO_POINTER(handle));
  }
}

static FlValue* encode_int(int64_t value) {
  return fl_value_new_int(value);
}

static void set_int(FlValue* map, const char* key, int64_t value) {
  fl_value_set_string_take(map, key, encode_int(value));
}

static FlValue* encode_timing(const VideoTiming& timing) {
  FlValue* map = fl_value_new_map();
  set_int(map, "count", timing.count);
  set_int(map, "sum_us", timing.sum_us);
  set_int(map, "max_us", timing.max_us);
  set_int(map, "p95_us", timing.P95Us());
  FlValue* buckets = fl_value_new_list();
  for (int64_t bucket : timing.buckets) {
    fl_value_append_take(buckets, encode_int(bucket));
  }
  fl_value_set_string_take(map, "buckets", buckets);
  return map;
}

static FlValue* encode_output(const VideoOutputDiagnostics& output,
                              const LinuxVideoOutputSnapshot& snapshot) {
  FlValue* map = fl_value_new_map();
  set_int(map, "output_id", output.id);
  set_int(map, "texture_id", snapshot.texture_id);
  fl_value_set_string_take(map, "renderer",
                           fl_value_new_string(snapshot.renderer));
  set_int(map, "thread_id", snapshot.last_thread_id);
  set_int(map, "update_callbacks", snapshot.update_callbacks);
  set_int(map, "populates", snapshot.populates);
  set_int(map, "renders", snapshot.renders);
  set_int(map, "resizes", snapshot.resizes);
  set_int(map, "size_queries_populate", snapshot.size_queries_populate);
  set_int(map, "size_queries_notify", snapshot.size_queries_notify);
  set_int(map, "size_queries", snapshot.size_queries());
  set_int(map, "context_switch_pairs", snapshot.context_switch_pairs);
  set_int(map, "updates_frame", snapshot.updates_frame);
  set_int(map, "updates_empty", snapshot.updates_empty);
  set_int(map, "renders_new", snapshot.renders_new);
  set_int(map, "renders_redraw", snapshot.renders_redraw);
  set_int(map, "renders_repeat", snapshot.renders_repeat);
  set_int(map, "renders_no_frame", snapshot.renders_no_frame);
  set_int(map, "frame_info_unavailable", snapshot.frame_info_unavailable);
  fl_value_set_string_take(map, "populate", encode_timing(snapshot.populate));
  fl_value_set_string_take(map, "render", encode_timing(snapshot.render));
  fl_value_set_string_take(map, "make_current",
                           encode_timing(snapshot.make_current));
  fl_value_set_string_take(map, "present_interval",
                           encode_timing(snapshot.present_interval));
  return map;
}

static FlValue* encode_manager(const VideoDiagnosticsShared& shared) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "scope", fl_value_new_string("manager"));
  set_int(map, "enable_epoch",
          (int64_t)shared.epoch.load(std::memory_order_relaxed));
  FlValue* limits = fl_value_new_list();
  for (int64_t limit : kVideoTimingLimitsUs) {
    fl_value_append_take(limits, encode_int(limit));
  }
  fl_value_set_string_take(map, "limits_us", limits);
  fl_value_set_string_take(map, "populate_batch_us",
                           encode_timing(shared.populate_batch.Snapshot()));
  return map;
}

void video_output_manager_set_diagnostics(VideoOutputManager* self,
                                          gboolean enabled) {
  self->diagnostics->SetEnabled(enabled);
}

void video_output_manager_set_frame_pacing(VideoOutputManager* self,
                                           gboolean enabled) {
  (*self->pacer)->SetEnabled(enabled);
}

FlValue* video_output_manager_read_diagnostics(VideoOutputManager* self) {
  if (!self->diagnostics->Enabled()) return fl_value_new_list();
  std::vector<std::shared_ptr<VideoOutputDiagnostics>> outputs;
  if (!self->diagnostics->TryList(outputs)) {
    return self->last_diagnostics != nullptr ? fl_value_ref(self->last_diagnostics)
                                             : fl_value_new_list();
  }
  FlValue* list = fl_value_new_list();
  if (!outputs.empty()) {
    fl_value_append_take(list, encode_manager(*self->diagnostics->shared()));
    for (const auto& output : outputs) {
      fl_value_append_take(list, encode_output(*output, output->Snapshot()));
    }
  }
  g_clear_pointer(&self->last_diagnostics, fl_value_unref);
  self->last_diagnostics = fl_value_ref(list);
  return list;
}
