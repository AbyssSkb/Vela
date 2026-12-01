#ifndef VELA_LINUX_CLIPBOARD_IMAGE_H_
#define VELA_LINUX_CLIPBOARD_IMAGE_H_

#include <gdk-pixbuf/gdk-pixbuf.h>

constexpr gsize kVelaClipboardImageLimit = 64u * 1024u * 1024u;

inline bool VelaImageFitsDimensions(gint width, gint height, gsize limit) {
  return width > 0 && height > 0 &&
      static_cast<guint64>(width) * static_cast<guint64>(height) <= limit / 4;
}

inline GdkPixbuf* VelaDecodeClipboardImage(const guint8* data, gsize length,
                                           GError** error,
                                           gsize limit = kVelaClipboardImageLimit) {
  if (data == nullptr || length == 0 || length > limit) {
    g_set_error_literal(error, GDK_PIXBUF_ERROR, GDK_PIXBUF_ERROR_FAILED,
                        "Clipboard image is too large or empty");
    return nullptr;
  }
  struct SizeCheck {
    gsize limit;
    bool rejected;
  } check{limit, false};
  g_autoptr(GdkPixbufLoader) loader = gdk_pixbuf_loader_new();
  g_signal_connect(loader, "size-prepared", G_CALLBACK(+[](
      GdkPixbufLoader* loader, gint width, gint height, gpointer user_data) {
    auto* check = static_cast<SizeCheck*>(user_data);
    if (!VelaImageFitsDimensions(width, height, check->limit)) {
      check->rejected = true;
      // Ask the decoder not to allocate the enormous original pixel buffer.
      // The operation is rejected below; the scaled image is never returned.
      gdk_pixbuf_loader_set_size(loader, 1, 1);
    }
  }), &check);
  g_autoptr(GError) decode_error = nullptr;
  bool loaded = gdk_pixbuf_loader_write(loader, data, length, &decode_error);
  if (loaded) {
    loaded = gdk_pixbuf_loader_close(loader, &decode_error);
  } else {
    gdk_pixbuf_loader_close(loader, nullptr);
  }
  auto* image = gdk_pixbuf_loader_get_pixbuf(loader);
  if (check.rejected || (image != nullptr && gdk_pixbuf_get_byte_length(image) > limit)) {
    g_set_error_literal(error, GDK_PIXBUF_ERROR, GDK_PIXBUF_ERROR_FAILED,
                        "Clipboard image dimensions exceed the limit");
    return nullptr;
  }
  if (!loaded || image == nullptr) {
    if (decode_error != nullptr) g_propagate_error(error, g_steal_pointer(&decode_error));
    else g_set_error_literal(error, GDK_PIXBUF_ERROR, GDK_PIXBUF_ERROR_FAILED,
                             "Cannot decode clipboard image");
    return nullptr;
  }
  return GDK_PIXBUF(g_object_ref(image));
}

inline GBytes* VelaEncodeClipboardImage(GdkPixbuf* image, GError** error,
                                        gsize limit = kVelaClipboardImageLimit) {
  struct Output {
    GByteArray* bytes;
    gsize limit;
  } output{g_byte_array_new(), limit};
  g_autoptr(GByteArray) bytes = output.bytes;
  if (!gdk_pixbuf_save_to_callback(image, +[](
      const gchar* data, gsize count, GError** error, gpointer user_data) -> gboolean {
    auto* output = static_cast<Output*>(user_data);
    if (count > output->limit - output->bytes->len) {
      g_set_error_literal(error, GDK_PIXBUF_ERROR, GDK_PIXBUF_ERROR_FAILED,
                          "Encoded clipboard image exceeds the limit");
      return FALSE;
    }
    g_byte_array_append(output->bytes, reinterpret_cast<const guint8*>(data),
                        static_cast<guint>(count));
    return TRUE;
  }, &output, "png", error, nullptr)) return nullptr;
  return g_byte_array_free_to_bytes(g_steal_pointer(&bytes));
}

#endif  // VELA_LINUX_CLIPBOARD_IMAGE_H_
