#ifndef RUNNER_CLIPBOARD_H_
#define RUNNER_CLIPBOARD_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

namespace vela {
bool WriteClipboardFiles(HWND owner, const std::vector<std::wstring>& paths);
bool WriteClipboardImage(HWND owner, const std::vector<uint8_t>& bytes);
}  // namespace vela

#endif  // RUNNER_CLIPBOARD_H_
