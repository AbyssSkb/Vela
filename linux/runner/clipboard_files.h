#ifndef VELA_CLIPBOARD_FILES_H_
#define VELA_CLIPBOARD_FILES_H_

#include <glib.h>

inline gchar* VelaClipboardFileUri(const gchar* path) {
  if (path == nullptr || !g_path_is_absolute(path)) return nullptr;
  return g_filename_to_uri(path, nullptr, nullptr);
}

inline gchar* VelaClipboardLocalPath(const gchar* uri) {
  g_autofree gchar* host = nullptr;
  gchar* path = g_filename_from_uri(uri, &host, nullptr);
  if (host != nullptr && g_ascii_strcasecmp(host, "localhost") != 0) {
    g_free(path);
    return nullptr;
  }
  return path;
}

#endif  // VELA_CLIPBOARD_FILES_H_
