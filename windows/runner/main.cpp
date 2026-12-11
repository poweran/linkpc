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

std::string FindDeepLinkArg(const std::vector<std::string>& args) {
  for (const auto& arg : args) {
    if (arg.rfind("linkpc://", 0) == 0) {
      return arg;
    }
  }
  return std::string();
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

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
