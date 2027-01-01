#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <tlhelp32.h>
#include <wininet.h>

#include <algorithm>
#include <cstdio>
#include <cwchar>
#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

namespace {

constexpr UINT kTrayIconId = 1;
constexpr UINT kWmTrayIcon = WM_APP + 1;

constexpr UINT kMenuToggleId = 1001;
constexpr UINT kMenuReconnectId = 1002;
constexpr UINT kMenuOpenId = 1003;
constexpr UINT kMenuQuitId = 1004;

bool TryGetString(const flutter::EncodableMap& map,
                  const char* key,
                  std::string* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
  if (const auto* val = std::get_if<std::string>(&it->second)) {
    *out = *val;
    return true;
  }
  return false;
}

bool TryGetInt64(const flutter::EncodableMap& map,
                 const char* key,
                 int64_t* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
    *out = *v64;
    return true;
  }
  if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<int64_t>(*v32);
    return true;
  }
  return false;
}

bool TryGetBool(const flutter::EncodableMap& map,
                const char* key,
                bool* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
  if (const auto* val = std::get_if<bool>(&it->second)) {
    *out = *val;
    return true;
  }
  return false;
}

std::wstring ResolvePowerShellExecutable() {
  wchar_t sys_dir[MAX_PATH] = {};
  UINT len = ::GetSystemDirectoryW(sys_dir, MAX_PATH);
  if (len > 0 && len < MAX_PATH) {
    std::wstring candidate =
        std::wstring(sys_dir, static_cast<size_t>(len)) +
        L"\\WindowsPowerShell\\v1.0\\powershell.exe";
    if (::GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
      return candidate;
    }
  }
  return L"powershell.exe";
}

std::wstring GetExecutableDirectory() {
  wchar_t exe_path[MAX_PATH] = {};
  DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return L"";
  std::wstring path(exe_path, len);
  size_t sep = path.find_last_of(L"\\/");
  if (sep == std::wstring::npos) return L"";
  return path.substr(0, sep);
}

void DisableWindowsProxyRegistry() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(
          HKEY_CURRENT_USER,
          L"Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings",
          0, KEY_SET_VALUE, &key) == ERROR_SUCCESS) {
    DWORD disabled = 0;
    ::RegSetValueExW(key, L"ProxyEnable", 0, REG_DWORD,
                     reinterpret_cast<const BYTE*>(&disabled),
                     sizeof(disabled));
    ::RegCloseKey(key);
  }
  ::InternetSetOptionW(nullptr, INTERNET_OPTION_SETTINGS_CHANGED, nullptr, 0);
  ::InternetSetOptionW(nullptr, INTERNET_OPTION_REFRESH, nullptr, 0);
}

void TerminateBundledSingBox() {
  std::wstring exe_dir = GetExecutableDirectory();
  HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) return;

  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  if (::Process32FirstW(snapshot, &entry)) {
    do {
      if (_wcsicmp(entry.szExeFile, L"sing-box.exe") == 0) {
        HANDLE proc = ::OpenProcess(
            PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE,
            entry.th32ProcessID);
        if (proc != nullptr) {
          bool should_terminate = exe_dir.empty();
          if (!should_terminate) {
            wchar_t proc_path[MAX_PATH] = {};
            DWORD path_len = MAX_PATH;
            if (::QueryFullProcessImageNameW(proc, 0, proc_path, &path_len)) {
              std::wstring full(proc_path, path_len);
              if (full.size() >= exe_dir.size() &&
                  _wcsnicmp(full.c_str(), exe_dir.c_str(), exe_dir.size()) == 0) {
                should_terminate = true;
              }
            }
          }
          if (should_terminate) {
            ::TerminateProcess(proc, 0);
          }
          ::CloseHandle(proc);
        }
      }
    } while (::Process32NextW(snapshot, &entry));
  }
  ::CloseHandle(snapshot);
}

std::wstring Utf8ToWide(const std::string& input) {
  if (input.empty()) return L"";
  int size_needed = ::MultiByteToWideChar(
      CP_UTF8, 0, input.data(), static_cast<int>(input.size()), nullptr, 0);
  if (size_needed <= 0) return L"";
  std::wstring wide(static_cast<size_t>(size_needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
                        wide.data(), size_needed);
  return wide;
}

std::wstring ResolveWindowsDnsBackupPath(
    const std::wstring& explicit_backup_path) {
  if (!explicit_backup_path.empty()) {
    return explicit_backup_path;
  }
  wchar_t appdata[MAX_PATH] = {};
  DWORD len = ::GetEnvironmentVariableW(L"APPDATA", appdata, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return L"";
  return std::wstring(appdata, len) +
         L"\\net.linkpc.client\\linkpc\\linkpc_windows_dns_backup.json";
}

void RestoreWindowsSystemDnsIfNeeded(const std::wstring& explicit_backup_path) {
  std::wstring backup_path = ResolveWindowsDnsBackupPath(explicit_backup_path);
  if (backup_path.empty()) return;
  if (::GetFileAttributesW(backup_path.c_str()) == INVALID_FILE_ATTRIBUTES) {
    return;
  }

  ::SetEnvironmentVariableW(L"LINKPC_DNS_BACKUP_PATH", backup_path.c_str());

  std::wstring cmd =
      L"powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden "
      L"-ExecutionPolicy Bypass -Command \""
      L"$p=$env:LINKPC_DNS_BACKUP_PATH;"
      L"if($p -and (Test-Path -LiteralPath $p)){"
      L"try{"
      L"$raw=[System.IO.File]::ReadAllText($p,[System.Text.Encoding]::UTF8)|ConvertFrom-Json;"
      L"$all=@(Get-NetAdapter -EA SilentlyContinue);"
      L"foreach($prop in $raw.PSObject.Properties){"
      L"$g=$prop.Name;$e=$prop.Value;$al=if($e -and $e.alias){$e.alias.ToString()}else{''};"
      L"$ad=$all|Where-Object{$_.InterfaceGuid.ToString()-eq $g}|Select-Object -First 1;"
      L"if(-not $ad -and $al){$ad=$all|Where-Object{$_.Name -eq $al}|Select-Object -First 1};"
      L"if($ad){"
      L"$s=@();if($e -and $null -ne $e.servers){$s=@($e.servers|ForEach-Object{$_.ToString().Trim()}|Where-Object{$_})};"
      L"if($s.Count -eq 0){Set-DnsClientServerAddress -InterfaceIndex $ad.ifIndex -ResetServerAddresses -EA SilentlyContinue}"
      L"else{Set-DnsClientServerAddress -InterfaceIndex $ad.ifIndex -ServerAddresses $s -EA SilentlyContinue}"
      L"}"
      L"}"
      L"}catch{}"
      L"Remove-Item -LiteralPath $p -Force -EA SilentlyContinue;"
      L"Clear-DnsClientCache -EA SilentlyContinue"
      L"}\"";

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  if (::CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, FALSE,
                       CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi)) {
    ::WaitForSingleObject(pi.hProcess, 4000);
    ::CloseHandle(pi.hProcess);
    ::CloseHandle(pi.hThread);
  }
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  if (HWND hwnd = GetHandle()) {
    // Allow non-elevated browser launches to forward linkpc:// deep links
    // via WM_COPYDATA even when linkpc is running elevated in TUN mode.
    ::ChangeWindowMessageFilterEx(hwnd, WM_COPYDATA, MSGFLT_ALLOW, nullptr);
  }

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  SetupWindowsChannel();
  SetupTrayIcon();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (IsTunnelActive()) {
    CleanupTunnelArtifacts();
  }
  RemoveTrayIcon();
  windows_channel_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetupWindowsChannel() {
  windows_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "net.linkpc.client/windows",
          &flutter::StandardMethodCodec::GetInstance());

  windows_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        if (method == "isElevated") {
          result->Success(flutter::EncodableValue(IsProcessElevated()));
          return;
        }
        if (method == "relaunchElevated") {
          result->Success(flutter::EncodableValue(RelaunchElevated()));
          return;
        }
        if (method == "launchUpdater") {
          std::string encoded_cmd;
          std::string work_dir;
          bool elevate = false;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            TryGetString(*map, "encodedCommand", &encoded_cmd);
            TryGetString(*map, "workingDir", &work_dir);
            TryGetBool(*map, "elevate", &elevate);
          }
          const std::string launch_res = LaunchUpdater(
              Utf8ToWide(encoded_cmd), Utf8ToWide(work_dir), elevate);
          result->Success(flutter::EncodableValue(launch_res));
          return;
        }
        if (method == "setDnsBackupPath") {
          if (const auto* path = std::get_if<std::string>(call.arguments())) {
            dns_backup_path_ = Utf8ToWide(*path);
          }
          result->Success();
          return;
        }
        if (method == "showWindow") {
          RestoreAndFocus();
          result->Success();
          return;
        }
        if (method == "updateTrayState") {
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            TryGetString(*map, "status", &current_status_);
            TryGetString(*map, "routingMode", &current_routing_mode_);
            TryGetString(*map, "desktopMode", &current_desktop_mode_);
            TryGetInt64(*map, "downSpeed", &current_down_speed_);
            TryGetInt64(*map, "upSpeed", &current_up_speed_);
            TryGetInt64(*map, "totalBytes", &current_total_bytes_);
            UpdateTrayTooltip();
          }
          result->Success();
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::SetupTrayIcon() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  taskbar_created_msg_ = ::RegisterWindowMessageW(L"TaskbarCreated");

  tray_data_ = {};
  tray_data_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_data_.hWnd = hwnd;
  tray_data_.uID = kTrayIconId;
  tray_data_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  tray_data_.uCallbackMessage = kWmTrayIcon;
  tray_data_.hIcon =
      ::LoadIconW(::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(tray_data_.szTip, L"linkpc");

  tray_added_ = ::Shell_NotifyIconW(NIM_ADD, &tray_data_) == TRUE;
  UpdateTrayTooltip();
}

void FlutterWindow::UpdateTrayTooltip() {
  if (!tray_added_) return;
  std::wstring tip = BuildStatusLabel();
  if (current_status_ == "connected") {
    tip += L"\n↓ " + FormatSpeed(current_down_speed_) + L"  ↑ " +
           FormatSpeed(current_up_speed_);
  }
  if (tip.size() >= 127) {
    tip.resize(126);
  }
  wcscpy_s(tray_data_.szTip, tip.c_str());
  tray_data_.uFlags = NIF_TIP;
  ::Shell_NotifyIconW(NIM_MODIFY, &tray_data_);
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_added_) return;
  ::Shell_NotifyIconW(NIM_DELETE, &tray_data_);
  tray_added_ = false;
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;

  std::wstring status_label = BuildStatusLabel();
  ::AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                status_label.c_str());

  if (current_status_ == "connected") {
    std::wstring traffic_line = L"↓ " + FormatSpeed(current_down_speed_) +
                                L"  ↑ " + FormatSpeed(current_up_speed_) +
                                L" • " + FormatBytes(current_total_bytes_);
    ::AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                  traffic_line.c_str());
  }

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);

  if (current_status_ == "connected") {
    ::AppendMenuW(menu, MF_STRING, kMenuToggleId, L"Отключить");
    ::AppendMenuW(menu, MF_STRING, kMenuReconnectId, L"Переподключить");
  } else if (current_status_ == "connecting" ||
             current_status_ == "disconnecting") {
    ::AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, kMenuToggleId,
                  L"Ожидание...");
  } else {
    ::AppendMenuW(menu, MF_STRING, kMenuToggleId, L"Подключить");
  }

  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuOpenId, L"Открыть linkpc");
  ::AppendMenuW(menu, MF_STRING, kMenuQuitId, L"Выход");

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  UINT cmd = ::TrackPopupMenu(
      menu, TPM_RIGHTBUTTON | TPM_NONOTIFY | TPM_RETURNCMD, pt.x, pt.y, 0, hwnd,
      nullptr);
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  switch (cmd) {
    case kMenuToggleId:
      if (windows_channel_) {
        const std::string action =
            IsTunnelActive() ? "disconnect" : "connect";
        windows_channel_->InvokeMethod(
            "trayAction", std::make_unique<flutter::EncodableValue>(action));
      }
      break;
    case kMenuReconnectId:
      if (windows_channel_) {
        windows_channel_->InvokeMethod(
            "trayAction",
            std::make_unique<flutter::EncodableValue>(std::string("reconnect")));
      }
      break;
    case kMenuOpenId:
      RestoreAndFocus();
      break;
    case kMenuQuitId:
      if (windows_channel_) {
        windows_channel_->InvokeMethod(
            "trayAction",
            std::make_unique<flutter::EncodableValue>(std::string("quit")));
      } else {
        CleanupTunnelArtifacts();
        Destroy();
      }
      break;
  }
}

bool FlutterWindow::IsTunnelActive() const {
  return current_status_ == "connected" || current_status_ == "connecting" ||
         current_status_ == "disconnecting";
}

bool FlutterWindow::IsProcessElevated() const {
  BOOL is_admin = FALSE;
  SID_IDENTIFIER_AUTHORITY nt_authority = SECURITY_NT_AUTHORITY;
  PSID admin_group = nullptr;
  if (::AllocateAndInitializeSid(&nt_authority, 2, SECURITY_BUILTIN_DOMAIN_RID,
                                 DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0,
                                 &admin_group)) {
    ::CheckTokenMembership(nullptr, admin_group, &is_admin);
    ::FreeSid(admin_group);
  }
  return is_admin == TRUE;
}

bool FlutterWindow::RelaunchElevated() {
  wchar_t exe_path[MAX_PATH] = {};
  DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return false;

  std::wstring work_dir = GetExecutableDirectory();
  HINSTANCE res = ::ShellExecuteW(
      GetHandle(), L"runas", exe_path, L"--tun-connect",
      work_dir.empty() ? nullptr : work_dir.c_str(), SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(res) > 32;
}

std::string FlutterWindow::LaunchUpdater(const std::wstring& encoded_command,
                                         const std::wstring& working_dir,
                                         bool elevate) {
  if (encoded_command.empty()) {
    return "ERROR:EMPTY_COMMAND";
  }

  const std::wstring ps_exe = ResolvePowerShellExecutable();
  const std::wstring params =
      L"-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " +
      encoded_command;
  const wchar_t* work_dir_ptr =
      working_dir.empty() ? nullptr : working_dir.c_str();

  if (elevate && !IsProcessElevated()) {
    SHELLEXECUTEINFOW sei{};
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.hwnd = GetHandle();
    sei.lpVerb = L"runas";
    sei.lpFile = ps_exe.c_str();
    sei.lpParameters = params.c_str();
    sei.lpDirectory = work_dir_ptr;
    sei.nShow = SW_HIDE;
    if (!::ShellExecuteExW(&sei)) {
      const DWORD err = ::GetLastError();
      if (err == ERROR_CANCELLED) {
        return "CANCELLED";
      }
      return "ERROR:" + std::to_string(err);
    }
    if (sei.hProcess != nullptr) {
      ::CloseHandle(sei.hProcess);
    }
    return "STARTED";
  }

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESHOWWINDOW;
  si.wShowWindow = SW_HIDE;
  PROCESS_INFORMATION pi{};

  // Never use DETACHED_PROCESS with powershell.exe: ConsoleHost requires a
  // backing conhost (allocated invisibly by CREATE_NO_WINDOW), otherwise
  // opening CONOUT$ fails with ERROR_INVALID_HANDLE and PowerShell exits
  // silently with code 0 before executing the update script.
  std::wstring cmd_with_breakaway = L"\"" + ps_exe + L"\" " + params;
  BOOL started = ::CreateProcessW(
      nullptr, cmd_with_breakaway.data(), nullptr, nullptr, FALSE,
      CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB,
      nullptr, work_dir_ptr, &si, &pi);

  if (!started) {
    std::wstring cmd_standard = L"\"" + ps_exe + L"\" " + params;
    started = ::CreateProcessW(
        nullptr, cmd_standard.data(), nullptr, nullptr, FALSE,
        CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP, nullptr, work_dir_ptr, &si,
        &pi);
  }

  if (!started) {
    return "ERROR:" + std::to_string(::GetLastError());
  }

  ::CloseHandle(pi.hProcess);
  ::CloseHandle(pi.hThread);
  return "STARTED";
}

void FlutterWindow::CleanupTunnelArtifacts() {
  DisableWindowsProxyRegistry();
  TerminateBundledSingBox();
  RestoreWindowsSystemDnsIfNeeded(dns_backup_path_);
}

std::wstring FlutterWindow::BuildStatusLabel() const {
  if (current_status_ == "connected") {
    std::wstring mode = current_desktop_mode_ == "tun" ? L"TUN" : L"Прокси";
    std::wstring route =
        current_routing_mode_ == "smart_ru_direct" ? L"Умный" : L"Полный";
    return L"linkpc • Активен (" + mode + L" · " + route + L")";
  }
  if (current_status_ == "connecting") {
    return L"linkpc • Подключение...";
  }
  if (current_status_ == "disconnecting") {
    return L"linkpc • Отключение...";
  }
  if (current_status_ == "error") {
    return L"linkpc • Ошибка шлюза";
  }
  return L"linkpc • Отключено";
}

std::wstring FlutterWindow::FormatSpeed(int64_t bytes_per_sec) const {
  if (bytes_per_sec <= 0) return L"0.0 Кбит/с";
  double bits_per_sec = static_cast<double>(bytes_per_sec) * 8.0;
  wchar_t buf[64] = {};
  if (bits_per_sec < 1000000.0) {
    swprintf_s(buf, L"%.1f Кбит/с", bits_per_sec / 1000.0);
  } else if (bits_per_sec < 1000000000.0) {
    swprintf_s(buf, L"%.1f Мбит/с", bits_per_sec / 1000000.0);
  } else {
    swprintf_s(buf, L"%.1f Гбит/с", bits_per_sec / 1000000000.0);
  }
  return std::wstring(buf);
}

std::wstring FlutterWindow::FormatBytes(int64_t bytes) const {
  if (bytes <= 0) return L"0 B";
  const wchar_t* units[] = {L"B", L"KB", L"MB", L"GB", L"TB"};
  double val = static_cast<double>(bytes);
  int idx = 0;
  while (val >= 1024.0 && idx < 4) {
    val /= 1024.0;
    ++idx;
  }
  wchar_t buf[64] = {};
  if (idx == 0) {
    swprintf_s(buf, L"%lld B", static_cast<long long>(bytes));
  } else {
    swprintf_s(buf, L"%.1f %ls", val, units[idx]);
  }
  return std::wstring(buf);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    SetupTrayIcon();
    return 0;
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_CLOSE:
      if (IsTunnelActive()) {
        Hide();
        return 0;
      }
      Destroy();
      return 0;

    case WM_QUERYENDSESSION:
      return TRUE;

    case WM_ENDSESSION:
      if (wparam == TRUE) {
        CleanupTunnelArtifacts();
        RemoveTrayIcon();
      }
      return 0;

    case kWmTrayIcon:
      if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK) {
        RestoreAndFocus();
      } else if (lparam == WM_RBUTTONUP || lparam == WM_CONTEXTMENU) {
        ShowTrayMenu();
      }
      return 0;

    case WM_COPYDATA: {
      const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (cds != nullptr && cds->dwData == kCopyDataDeepLink) {
        if (cds->cbData > 0 && cds->lpData != nullptr && windows_channel_) {
          std::string uri(static_cast<const char*>(cds->lpData), cds->cbData);
          windows_channel_->InvokeMethod(
              "onDeepLink", std::make_unique<flutter::EncodableValue>(uri));
        }
        RestoreAndFocus();
        return TRUE;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
