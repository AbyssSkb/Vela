#include "clipboard.h"

#include <shellapi.h>
#include <future>
#include <iostream>
#include <stdexcept>
#include <thread>

namespace {
void Require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}

struct Window {
  HWND handle = CreateWindowExW(0, L"STATIC", L"Vela clipboard test", 0,
                                0, 0, 0, 0, nullptr, nullptr, nullptr, nullptr);
  ~Window() { if (handle) DestroyWindow(handle); }
};

struct ClipboardRead {
  explicit ClipboardRead(HWND window) {
    Require(OpenClipboard(window), "open clipboard for readback");
  }
  ~ClipboardRead() { CloseClipboard(); }
};
}  // namespace

int main() {
  try {
    Window writer, reader;
    Require(writer.handle && reader.handle, "create clipboard windows");
    const std::vector<std::wstring> paths = {
        L"C:\\Example files\\a.txt", L"C:\\Example files\\\u4e2d\u6587.png"};
    Require(vela::WriteClipboardFiles(writer.handle, paths), "publish file list");
    {
      ClipboardRead clipboard(reader.handle);
      auto drop = static_cast<HDROP>(GetClipboardData(CF_HDROP));
      Require(drop != nullptr, "read CF_HDROP");
      Require(DragQueryFileW(drop, 0xffffffff, nullptr, 0) == paths.size(),
              "file count");
      for (UINT index = 0; index < paths.size(); ++index) {
        const UINT length = DragQueryFileW(drop, index, nullptr, 0);
        std::wstring actual(length + 1, L'\0');
        Require(DragQueryFileW(drop, index, actual.data(), length + 1) == length,
                "read full path");
        actual.resize(length);
        Require(actual == paths[index], "file path roundtrip");
      }
    }
    std::promise<bool> locked;
    std::promise<void> release;
    auto release_future = release.get_future();
    std::thread holder([&] {
      const bool open = OpenClipboard(reader.handle) != FALSE;
      locked.set_value(open);
      release_future.wait();
      if (open) CloseClipboard();
    });
    const bool acquired = locked.get_future().get();
    const bool reported_success = vela::WriteClipboardFiles(writer.handle, paths);
    release.set_value();
    holder.join();
    Require(acquired && !reported_success, "busy clipboard must report failure");
    // A 1x1, 24-bit red BMP, including the padded pixel row.
    const std::vector<uint8_t> image = {
        0x42, 0x4d, 58, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0,
        40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 24, 0,
        0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0};
    Require(vela::WriteClipboardImage(writer.handle, image), "publish bitmap");
    Require(!vela::WriteClipboardImage(writer.handle, {1, 2, 3}),
            "invalid image must report failure");
    {
      ClipboardRead clipboard(reader.handle);
      auto bitmap = static_cast<HBITMAP>(GetClipboardData(CF_BITMAP));
      Require(bitmap != nullptr, "read CF_BITMAP");
      BITMAPINFO info{};
      info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
      info.bmiHeader.biWidth = 1;
      info.bmiHeader.biHeight = 1;
      info.bmiHeader.biPlanes = 1;
      info.bmiHeader.biBitCount = 32;
      info.bmiHeader.biCompression = BI_RGB;
      uint8_t pixel[4]{};
      HDC dc = GetDC(nullptr);
      const int rows = GetDIBits(dc, bitmap, 0, 1, pixel, &info, DIB_RGB_COLORS);
      ReleaseDC(nullptr, dc);
      Require(rows == 1 && pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 255,
              "bitmap pixel roundtrip");
      EmptyClipboard();
    }
    std::cout << "Windows clipboard readback passed.\n";
    return 0;
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
