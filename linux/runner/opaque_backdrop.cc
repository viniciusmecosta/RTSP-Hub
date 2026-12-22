#include "opaque_backdrop.h"

#include <epoxy/gl.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

namespace {

constexpr char kOverrideVariable[] = "RTSP_HUB_OPAQUE_VIEW";
constexpr char kOpenGLRendererType[] = "FlViewRendererOpenGL";

struct OpaqueBackdrop {
  GdkWindow* window = nullptr;
  GdkGLContext* context = nullptr;
  GLuint texture = 0;
  gboolean unsupported = FALSE;
};

void release(OpaqueBackdrop* backdrop) {
  g_clear_object(&backdrop->context);
  backdrop->window = nullptr;
  backdrop->texture = 0;
}

gboolean prepare(OpaqueBackdrop* backdrop, GdkWindow* window) {
  if (backdrop->unsupported) return FALSE;
  if (backdrop->window == window) return TRUE;
  release(backdrop);
  backdrop->context = gdk_window_create_gl_context(window, nullptr);
  if (backdrop->context == nullptr ||
      !gdk_gl_context_realize(backdrop->context, nullptr) ||
      gdk_gl_context_get_use_es(backdrop->context)) {
    release(backdrop);
    backdrop->unsupported = TRUE;
    return FALSE;
  }
  constexpr guint8 kBlack[4] = {};
  gdk_gl_context_make_current(backdrop->context);
  glGenTextures(1, &backdrop->texture);
  glBindTexture(GL_TEXTURE_2D, backdrop->texture);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB8, 1, 1, 0, GL_RGB, GL_UNSIGNED_BYTE,
               kBlack);
  glBindTexture(GL_TEXTURE_2D, 0);
  glFlush();
  backdrop->window = window;
  return TRUE;
}

gboolean draw_cb(GtkWidget* renderer, cairo_t* cr, gpointer user_data) {
  auto* backdrop = static_cast<OpaqueBackdrop*>(user_data);
  GdkWindow* window = gtk_widget_get_window(renderer);
  if (window == nullptr || !prepare(backdrop, window)) return FALSE;
  if (gdk_gl_context_get_current() == nullptr) {
    gdk_gl_context_make_current(backdrop->context);
  }
  const int scale = gdk_window_get_scale_factor(window);
  gdk_cairo_draw_from_gl(cr, window, backdrop->texture, GL_TEXTURE, scale, 0, 0,
                         gdk_window_get_width(window) * scale,
                         gdk_window_get_height(window) * scale);
  return FALSE;
}

void unrealize_cb(GtkWidget*, gpointer user_data) {
  release(static_cast<OpaqueBackdrop*>(user_data));
}

void destroy_cb(gpointer user_data, GClosure*) {
  auto* backdrop = static_cast<OpaqueBackdrop*>(user_data);
  release(backdrop);
  delete backdrop;
}

void find_opengl_renderer(GtkWidget* widget, gpointer user_data) {
  auto** found = static_cast<GtkWidget**>(user_data);
  if (*found != nullptr) return;
  if (g_strcmp0(G_OBJECT_TYPE_NAME(widget), kOpenGLRendererType) == 0) {
    *found = widget;
  } else if (GTK_IS_CONTAINER(widget)) {
    gtk_container_forall(GTK_CONTAINER(widget), find_opengl_renderer,
                         user_data);
  }
}

}

void opaque_backdrop_install(GtkWidget* view) {
#ifdef GDK_WINDOWING_X11
  if (g_strcmp0(g_getenv(kOverrideVariable), "0") == 0 ||
      !GDK_IS_X11_DISPLAY(gtk_widget_get_display(view))) {
    return;
  }
  GtkWidget* renderer = nullptr;
  find_opengl_renderer(view, &renderer);
  if (renderer == nullptr) return;
  auto* backdrop = new OpaqueBackdrop();
  g_signal_connect(renderer, "unrealize", G_CALLBACK(unrealize_cb), backdrop);
  g_signal_connect_data(renderer, "draw", G_CALLBACK(draw_cb), backdrop,
                        destroy_cb, static_cast<GConnectFlags>(0));
#endif
}
