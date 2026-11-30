#include "flutter_window.h"

#include <optional>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {
constexpr UINT kTrayMessage = WM_APP + 1;
constexpr UINT kOpenLoom = 1;
constexpr UINT kExitLoom = 2;
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  tray_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "loom/desktop",
          &flutter::StandardMethodCodec::GetInstance());
  tray_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "setCloseToTray") {
      result->NotImplemented();
      return;
    }
    const auto* enabled = call.arguments()
        ? std::get_if<bool>(call.arguments()) : nullptr;
    if (!enabled) {
      result->Error("invalid_argument", "Expected a boolean");
      return;
    }
    close_to_tray_ = *enabled;
    result->Success();
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  tray_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

bool FlutterWindow::HideInTray(HWND window) {
  tray_icon_.cbSize = sizeof(tray_icon_);
  tray_icon_.hWnd = window;
  tray_icon_.uID = 1;
  tray_icon_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  tray_icon_.uCallbackMessage = kTrayMessage;
  tray_icon_.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(tray_icon_.szTip, L"Loom");
  if (!Shell_NotifyIconW(NIM_ADD, &tray_icon_)) {
    return false;
  }
  hidden_in_tray_ = true;
  ShowWindow(window, SW_HIDE);
  return true;
}

void FlutterWindow::RemoveTrayIcon() {
  if (hidden_in_tray_) {
    Shell_NotifyIconW(NIM_DELETE, &tray_icon_);
    hidden_in_tray_ = false;
  }
}

void FlutterWindow::RestoreFromTray(HWND window) {
  RemoveTrayIcon();
  ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window);
}

void FlutterWindow::ShowTrayMenu(HWND window) {
  HMENU menu = CreatePopupMenu();
  if (!menu) {
    RestoreFromTray(window);
    return;
  }
  AppendMenuW(menu, MF_STRING, kOpenLoom, L"打开 Loom");
  AppendMenuW(menu, MF_STRING, kExitLoom, L"退出 Loom");
  POINT cursor{};
  GetCursorPos(&cursor);
  SetForegroundWindow(window);
  const auto command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                      cursor.x, cursor.y, 0, window, nullptr);
  DestroyMenu(menu);
  PostMessageW(window, WM_NULL, 0, 0);
  if (command == kOpenLoom) {
    RestoreFromTray(window);
  } else if (command == kExitLoom) {
    DestroyWindow(window);
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE && close_to_tray_) {
    if (hidden_in_tray_ || HideInTray(hwnd)) {
      return 0;
    }
  }
  if (message == kTrayMessage && hidden_in_tray_) {
    if (lparam == WM_LBUTTONUP) {
      RestoreFromTray(hwnd);
    } else if (lparam == WM_RBUTTONUP) {
      ShowTrayMenu(hwnd);
    }
    return 0;
  }
  if (taskbar_created_ && message == taskbar_created_ && hidden_in_tray_) {
    hidden_in_tray_ = false;
    if (!HideInTray(hwnd)) {
      RestoreFromTray(hwnd);
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
