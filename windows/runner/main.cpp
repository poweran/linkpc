#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\net.linkpc.client.single_instance";
constexpr const wchar_t kRunnerWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr const wchar_t kAppWindowTitle[] = L"linkpc";

bool HasFlag(const std::vector<std::string>& args, const char* flag) {
  for (const auto& arg : args) {
    if (arg == flag) return true;
  }
  return false;
}

std::string TrimQuotes(const std::string& input) {
  size_t start = 0;
  size_t end = input.size();
  while (start < end &&
         (input[start] == ' ' || input[start] == '\t' ||
          input[start] == '"' || input[start] == '\'')) {
    ++start;
  }
  while (end > start &&
         (input[end - 1] == ' ' || input[end - 1] == '\t' ||
          input[end - 1] == '"' || input[end - 1] == '\'')) {
    --end;
  }
  return input.substr(start, end - start);
}

bool StartsWithLinkpcScheme(const std::string& s) {
  constexpr const char kPrefix[] = "linkpc://";
  constexpr size_t kLen = sizeof(kPrefix) - 1;
  if (s.size() < kLen) return false;
  for (size_t i = 0; i < kLen; ++i) {
    char c = s[i];
    if (c >= 'A' && c <= 'Z') {
      c = static_cast<char>(c - 'A' + 'a');
    }
    if (c != kPrefix[i]) return false;
  }
  return true;
}

std::string FindDeepLinkArg(const std::vector<std::string>& args) {
  for (const auto& arg : args) {
    std::string cleaned = TrimQuotes(arg);
    if (StartsWithLinkpcScheme(cleaned)) {
      return cleaned;
    }
  }
  return std::string();
}

void SetRegistryWideString(HKEY key,
                           const wchar_t* value_name,
                           const std::wstring& value) {
  const DWORD byte_len =
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t));
  ::RegSetValueExW(key, value_name, 0, REG_SZ,
                   reinterpret_cast<const BYTE*>(value.c_str()), byte_len);
}

void RegisterLinkpcUrlProtocol() {
  wchar_t exe_path[MAX_PATH] = {};
  DWORD len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return;

  std::wstring exe(exe_path, len);
  HKEY root_key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, L"Software\\Classes\\linkpc", 0,
                        nullptr, REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr,
                        &root_key, nullptr) != ERROR_SUCCESS) {
    return;
  }

  SetRegistryWideString(root_key, nullptr, L"URL:linkpc Protocol");
  SetRegistryWideString(root_key, L"URL Protocol", L"");

  HKEY icon_key = nullptr;
  if (::RegCreateKeyExW(root_key, L"DefaultIcon", 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr, &icon_key,
                        nullptr) == ERROR_SUCCESS) {
    std::wstring icon_val = L"\"" + exe + L"\",0";
    SetRegistryWideString(icon_key, nullptr, icon_val);
    ::RegCloseKey(icon_key);
  }

  HKEY cmd_key = nullptr;
  if (::RegCreateKeyExW(root_key, L"shell\\open\\command", 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr, &cmd_key,
                        nullptr) == ERROR_SUCCESS) {
    std::wstring cmd_val = L"\"" + exe + L"\" \"%1\"";
    SetRegistryWideString(cmd_key, nullptr, cmd_val);
    ::RegCloseKey(cmd_key);
  }

  ::RegCloseKey(root_key);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  RegisterLinkpcUrlProtocol();

  std::vector<std::string> command_line_arguments = GetCommandLineArguments();
  const bool is_tun_relaunch = HasFlag(command_line_arguments, "--tun-connect");
  const std::string deep_link_arg = FindDeepLinkArg(command_line_arguments);

  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
  DWORD mutex_err = ::GetLastError();

  if (instance_mutex != nullptr && mutex_err == ERROR_ALREADY_EXISTS) {
    if (is_tun_relaunch) {
      // Wait briefly for the previous non-elevated instance to exit cleanly.
      ::WaitForSingleObject(instance_mutex, 3500);
    } else {
      HWND existing = ::FindWindowW(kRunnerWindowClass, kAppWindowTitle);
      if (existing != nullptr) {
        ::AllowSetForegroundWindow(ASFW_ANY);
        COPYDATASTRUCT cds{};
        cds.dwData = FlutterWindow::kCopyDataDeepLink;
        if (!deep_link_arg.empty()) {
          cds.cbData = static_cast<DWORD>(deep_link_arg.size());
          cds.lpData = const_cast<char*>(deep_link_arg.data());
        } else {
          cds.cbData = 0;
          cds.lpData = nullptr;
        }
        ::SendMessageTimeoutW(existing, WM_COPYDATA, 0,
                              reinterpret_cast<LPARAM>(&cds),
                              SMTO_ABORTIFHUNG, 1500, nullptr);
      }
      ::CloseHandle(instance_mutex);
      return EXIT_SUCCESS;
    }
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(540, 760);
  if (!window.Create(kAppWindowTitle, origin, size)) {
    if (instance_mutex != nullptr) {
      ::ReleaseMutex(instance_mutex);
      ::CloseHandle(instance_mutex);
    }
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (instance_mutex != nullptr) {
    ::ReleaseMutex(instance_mutex);
    ::CloseHandle(instance_mutex);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
