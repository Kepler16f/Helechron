#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdlib>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {
constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\top.celechron.helechron.SINGLE_INSTANCE";
constexpr const wchar_t kWindowTitle[] = L"Helechron";
constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

// Ensure libmpv/libcurl always bypasses HTTP_PROXY/HTTPS_PROXY for our local
// 127.0.0.1 loopback stream proxy even when a VPN/proxy sets env vars.
void EnsureLoopbackNoProxy() {
  const wchar_t* vars[] = {L"NO_PROXY", L"no_proxy"};
  for (const wchar_t* name : vars) {
    DWORD needed = ::GetEnvironmentVariableW(name, nullptr, 0);
    std::wstring current;
    if (needed > 0) {
      current.resize(needed);
      DWORD written = ::GetEnvironmentVariableW(name, &current[0], needed);
      current.resize(written);
    }
    std::wstring updated = current;
    auto appendIfMissing = [&](const wchar_t* token) {
      if (updated.find(token) == std::wstring::npos) {
        if (!updated.empty() && updated.back() != L',') {
          updated.push_back(L',');
        }
        updated.append(token);
      }
    };
    appendIfMissing(L"127.0.0.1");
    appendIfMissing(L"localhost");
    appendIfMissing(L"::1");
    ::SetEnvironmentVariableW(name, updated.c_str());
    _wputenv_s(name, updated.c_str());
  }
}
}  // namespace

UINT GetActivateInstanceMessage() {
  static const UINT msg =
      ::RegisterWindowMessageW(L"top.celechron.helechron.ACTIVATE_INSTANCE");
  return msg;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Single-instance guard: never spawn a second window when clicked again.
  HANDLE single_instance_mutex =
      ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
  if (single_instance_mutex != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(kWindowClassName, kWindowTitle);
    if (existing != nullptr) {
      ::AllowSetForegroundWindow(ASFW_ANY);
      ::PostMessageW(existing, GetActivateInstanceMessage(), 0, 0);
    }
    ::CloseHandle(single_instance_mutex);
    return EXIT_SUCCESS;
  }

  // Ensure local loopback proxy is always excluded from HTTP_PROXY before
  // libmpv/libcurl initializes.
  EnsureLoopbackNoProxy();

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1180, 760);
  if (!window.Create(kWindowTitle, origin, size)) {
    if (single_instance_mutex != nullptr) {
      ::ReleaseMutex(single_instance_mutex);
      ::CloseHandle(single_instance_mutex);
    }
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance_mutex != nullptr) {
    ::ReleaseMutex(single_instance_mutex);
    ::CloseHandle(single_instance_mutex);
  }
  return EXIT_SUCCESS;
}
