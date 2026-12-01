#ifndef RUNNER_DESKTOP_INTEGRATION_H_
#define RUNNER_DESKTOP_INTEGRATION_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>
#include <optional>
#include <string>

#include "../../shared/desktop/tray_activity.h"
#include "../../shared/desktop/shutdown_request.h"

class DesktopIntegration {
 public:
  DesktopIntegration(HWND window, flutter::BinaryMessenger* messenger);
  ~DesktopIntegration();

  std::optional<LRESULT> HandleMessage(UINT message, WPARAM wparam,
                                       LPARAM lparam);
  void RequestQuit(bool system = false);

 private:
  void AddTray();
  void UpdateTray();
  void ShowWindow();
  void ShowMenu();
  void Emit(const char* event);
  void FinishQuit(vela::ShutdownRequest::Resolution resolution);
  bool SetLaunchAtLogin(bool enabled);
  std::string LoginStatus() const;
  void HandleBackground(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleFiles(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleClipboard(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  HWND window_;
  UINT taskbar_created_;
  HANDLE network_change_ = nullptr;
  HANDLE address_change_ = nullptr;
  bool tray_available_ = false;
  bool background_enabled_ = true;
  vela::TrayActivity activity_;
  vela::ShutdownRequest shutdown_;
  UINT_PTR shutdown_timer_ = 0;
  std::wstring node_status_ = L"Starting";
  std::wstring open_label_ = L"Open Vela";
  std::wstring quit_label_ = L"Quit";
  std::wstring incoming_label_ = L"Incoming transfer";
  std::wstring transferring_label_ = L"Transferring";
  std::wstring completed_label_ = L"Transfer complete";
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> background_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> files_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> clipboard_;
};

#endif  // RUNNER_DESKTOP_INTEGRATION_H_
