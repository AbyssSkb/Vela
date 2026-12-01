#include "clipboard.h"

#include <objidl.h>
#include <gdiplus.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shlwapi.h>

#include <algorithm>
#include <limits>
#include <memory>

namespace vela {
namespace {
// SetClipboardData transfers ownership only on success. EmptyClipboard must
// have a real window owner or SetClipboardData may fail.
bool Publish(HWND owner, UINT format, HANDLE data) {
  if (!owner || !OpenClipboard(owner)) return false;
  const bool published = EmptyClipboard() && SetClipboardData(format, data);
  CloseClipboard();
  return published;
}
}  // namespace

bool WriteClipboardFiles(HWND owner, const std::vector<std::wstring>& paths) {
  if (paths.empty()) return false;
  size_t characters = 1;
  for (const auto& path : paths) {
    if (path.empty() || path.find(L'\0') != std::wstring::npos) return false;
    characters += path.size() + 1;
  }
  HGLOBAL data = GlobalAlloc(GHND, sizeof(DROPFILES) + characters * sizeof(wchar_t));
  if (!data) return false;
  auto* header = static_cast<DROPFILES*>(GlobalLock(data));
  if (!header) {
    GlobalFree(data);
    return false;
  }
  header->pFiles = sizeof(DROPFILES);
  header->fWide = TRUE;
  auto* cursor = reinterpret_cast<wchar_t*>(header + 1);
  for (const auto& path : paths) {
    cursor = std::copy(path.begin(), path.end(), cursor) + 1;
  }
  GlobalUnlock(data);
  if (Publish(owner, CF_HDROP, data)) return true;
  GlobalFree(data);
  return false;
}

bool WriteClipboardImage(HWND owner, const std::vector<uint8_t>& bytes) {
  if (bytes.empty() || bytes.size() > (std::numeric_limits<UINT>::max)()) return false;
  auto release = [](IStream* stream) { stream->Release(); };
  std::unique_ptr<IStream, decltype(release)> stream(
      SHCreateMemStream(bytes.data(), static_cast<UINT>(bytes.size())), release);
  if (!stream) return false;
  Gdiplus::GdiplusStartupInput input;
  ULONG_PTR token = 0;
  if (Gdiplus::GdiplusStartup(&token, &input, nullptr) != Gdiplus::Ok) return false;
  HBITMAP bitmap = nullptr;
  {
    Gdiplus::Bitmap image(stream.get());
    if (image.GetLastStatus() == Gdiplus::Ok) {
      if (image.GetHBITMAP(Gdiplus::Color(0, 0, 0), &bitmap) != Gdiplus::Ok) {
        if (bitmap) DeleteObject(bitmap);
        bitmap = nullptr;
      }
    }
  }
  Gdiplus::GdiplusShutdown(token);
  if (!bitmap) return false;
  if (Publish(owner, CF_BITMAP, bitmap)) return true;
  DeleteObject(bitmap);
  return false;
}
}  // namespace vela
