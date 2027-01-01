#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <cstdint>
#include <memory>
#include <string>

#include "win32_window.h"

// A window that hosts the Flutter view, Windows system tray integration,
// single-instance deep link handling, and UAC elevation helpers.
class FlutterWindow : public Win32Window {
 public:
  static constexpr ULONG_PTR kCopyDataDeepLink = 0x4C504331;  // 'LPC1'

  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void SetupWindowsChannel();
  void SetupTrayIcon();
  void UpdateTrayTooltip();
  void RemoveTrayIcon();
  void ShowTrayMenu();

  bool IsTunnelActive() const;
  bool IsProcessElevated() const;
  bool RelaunchElevated();
  std::string LaunchUpdater(const std::wstring& encoded_command,
                            const std::wstring& working_dir,
                            bool elevate);
  void CleanupTunnelArtifacts();

  std::wstring BuildStatusLabel() const;
  std::wstring FormatSpeed(int64_t bytes_per_sec) const;
  std::wstring FormatBytes(int64_t bytes) const;

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> windows_channel_;

  NOTIFYICONDATAW tray_data_{};
  bool tray_added_ = false;
  UINT taskbar_created_msg_ = 0;

  std::string current_status_ = "disconnected";
  std::string current_routing_mode_ = "smart_ru_direct";
  std::string current_desktop_mode_ = "tun";
  int64_t current_down_speed_ = 0;
  int64_t current_up_speed_ = 0;
  int64_t current_total_bytes_ = 0;
  std::wstring dns_backup_path_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
