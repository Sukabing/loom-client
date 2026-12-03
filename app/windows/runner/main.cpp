#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <commctrl.h>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr int kOpenExisting = 100;
constexpr int kOpenNew = 101;

BOOL CALLBACK FindLoomWindow(HWND window, LPARAM data) {
  DWORD pid = 0;
  GetWindowThreadProcessId(window, &pid);
  if (pid == GetCurrentProcessId() || GetWindow(window, GW_OWNER)) {
    return TRUE;
  }
  wchar_t window_class[64] = {};
  GetClassNameW(window, window_class, ARRAYSIZE(window_class));
  if (wcscmp(window_class, L"FLUTTER_RUNNER_WIN32_WINDOW") != 0) {
    return TRUE;
  }
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return TRUE;
  std::wstring image(32768, L'\0');
  DWORD length = static_cast<DWORD>(image.size());
  const BOOL found = QueryFullProcessImageNameW(process, 0, image.data(), &length);
  CloseHandle(process);
  if (!found) return TRUE;
  image.resize(length);
  const auto executable = image.substr(image.find_last_of(L"\\/") + 1);
  if (_wcsicmp(executable.c_str(), L"loom.exe") != 0) return TRUE;
  auto& existing = *reinterpret_cast<HWND*>(data);
  if (!existing || IsWindowVisible(window)) existing = window;
  return !IsWindowVisible(window);
}

int ChooseLoomInstance() {
  const TASKDIALOG_BUTTON buttons[] = {
      {kOpenExisting, L"打开已有 Loom"},
      {kOpenNew, L"打开新 Loom"},
  };
  TASKDIALOGCONFIG dialog{};
  dialog.cbSize = sizeof(dialog);
  dialog.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION;
  dialog.pszWindowTitle = L"Loom";
  dialog.pszMainInstruction = L"Loom 已在运行";
  dialog.pszContent = L"可以返回已有的窗口，也可以另外打开一个 Loom。";
  dialog.cButtons = ARRAYSIZE(buttons);
  dialog.pButtons = buttons;
  dialog.nDefaultButton = kOpenExisting;
  int button = IDCANCEL;
  if (FAILED(TaskDialogIndirect(&dialog, &button, nullptr, nullptr))) {
    const auto choice = MessageBoxW(nullptr,
        L"Loom 已在运行。选「是」打开已有窗口，选「否」打开新窗口。",
        L"Loom", MB_YESNOCANCEL | MB_ICONQUESTION);
    if (choice == IDYES) return kOpenExisting;
    if (choice == IDNO) return kOpenNew;
  }
  return button;
}

void ActivateLoomWindow(HWND window) {
  if (!IsWindowVisible(window)) {
    // Ask the tray handler to restore the window and remove its tray icon.
    // This also works with Loom versions predating the launch prompt.
    SendMessageTimeoutW(window, WM_APP + 1, 1, WM_LBUTTONUP,
                        SMTO_ABORTIFHUNG, 1500, nullptr);
  }
  ShowWindowAsync(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
  if (!SetForegroundWindow(window)) {
    FLASHWINFO flash{sizeof(flash), window, FLASHW_TRAY, 3, 0};
    FlashWindowEx(&flash);
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Serialize the short interval before a first instance has a window to find.
  HANDLE startup = CreateMutexW(nullptr, FALSE, L"Local\\LoomClientStartup");
  const DWORD waited = startup ? WaitForSingleObject(startup, 4000) : WAIT_FAILED;
  const auto release_startup = [startup, waited]() {
    if (waited == WAIT_OBJECT_0 || waited == WAIT_ABANDONED) ReleaseMutex(startup);
    if (startup) CloseHandle(startup);
  };
  HWND existing = nullptr;
  EnumWindows(FindLoomWindow, reinterpret_cast<LPARAM>(&existing));
  if (existing) {
    release_startup();
    startup = nullptr;
    const int choice = ChooseLoomInstance();
    if (choice != kOpenNew) {
      if (choice == kOpenExisting) {
        existing = nullptr;
        EnumWindows(FindLoomWindow, reinterpret_cast<LPARAM>(&existing));
        if (existing) {
          ActivateLoomWindow(existing);
          ::CoUninitialize();
          return EXIT_SUCCESS;
        }
      } else {
        ::CoUninitialize();
        return EXIT_SUCCESS;
      }
    }
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"loom", origin, size)) {
    if (startup) release_startup();
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  if (startup) release_startup();
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
