#include "flutter_window.h"

#include <dwmapi.h>
#include <flutter/method_call.h>
#include <flutter/standard_method_codec.h>
#include <algorithm>

#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_TEXT_COLOR
#define DWMWA_TEXT_COLOR 36
#endif

namespace {

// 0xAARRGGBB as sent by Dart, to the BGR order the Win32 APIs expect.
COLORREF ToColorRef(const int32_t argb) {
  return RGB((argb >> 16) & 0xFF, (argb >> 8) & 0xFF, argb & 0xFF);
}

std::optional<int32_t> ReadInt(const flutter::EncodableMap& arguments,
                               const char* key) {
  const auto found = arguments.find(flutter::EncodableValue(key));
  if (found == arguments.end()) {
    return std::nullopt;
  }
  if (const auto* value = std::get_if<int32_t>(&found->second)) {
    return *value;
  }
  if (const auto* value = std::get_if<int64_t>(&found->second)) {
    return static_cast<int32_t>(*value);
  }
  if (const auto* value = std::get_if<double>(&found->second)) {
    return static_cast<int32_t>(*value);
  }
  return std::nullopt;
}

std::optional<std::string> ReadString(const flutter::EncodableMap& arguments,
                                      const char* key) {
  const auto found = arguments.find(flutter::EncodableValue(key));
  if (found == arguments.end()) {
    return std::nullopt;
  }
  if (const auto* value = std::get_if<std::string>(&found->second)) {
    return *value;
  }
  return std::nullopt;
}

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

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "viewfile/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "windowCommand") {
          const auto* const arguments =
              std::get_if<flutter::EncodableMap>(call.arguments());
          const auto action =
              arguments ? ReadString(*arguments, "action") : std::nullopt;
          HWND window = GetHandle();
          if (!action || window == nullptr) {
            result->Error("Bad arguments", "windowCommand needs an action.");
            return;
          }
          if (*action == "minimize") {
            ShowWindow(window, SW_MINIMIZE);
          } else if (*action == "maximize") {
            ShowWindow(window, SW_MAXIMIZE);
          } else if (*action == "restore") {
            ShowWindow(window, SW_RESTORE);
          } else if (*action == "drag") {
            // 自绘标题条的拖动：系统只在没最大化的窗口上把那条带子判成标题栏，
            // 最大化以后点击会作为客户区事件进到 Flutter，所以由这里起移动循环。
            if (IsZoomed(window)) {
              // 拖已最大化的窗口：先按光标在窗口里的相对位置还原，再交给系统拖动。
              POINT cursor;
              GetCursorPos(&cursor);
              RECT maximized;
              GetWindowRect(window, &maximized);
              const int zoomed_width =
                  std::max(1, static_cast<int>(maximized.right - maximized.left));
              const int zoomed_height =
                  std::max(1, static_cast<int>(maximized.bottom - maximized.top));
              const double fx = static_cast<double>(cursor.x - maximized.left) / zoomed_width;
              const double fy = static_cast<double>(cursor.y - maximized.top) / zoomed_height;
              ShowWindow(window, SW_RESTORE);
              RECT restored;
              GetWindowRect(window, &restored);
              const int width = restored.right - restored.left;
              const int height = restored.bottom - restored.top;
              SetWindowPos(window, nullptr,
                           cursor.x - static_cast<int>(fx * static_cast<double>(width)),
                           cursor.y - static_cast<int>(fy * static_cast<double>(height)),
                           0, 0, SWP_NOSIZE | SWP_NOZORDER);
            }
            ReleaseCapture();
            SendMessage(window, WM_SYSCOMMAND, SC_MOVE | 0x0002, 0);
          } else if (*action == "close") {
            // The app's own close flow (disconnect, confirm, wait) runs on
            // WM_CLOSE, so the runner never destroys the window directly.
            PostMessage(window, WM_CLOSE, 0, 0);
          } else {
            result->Error("Bad arguments", "Unknown window action.");
            return;
          }
          result->Success();
          return;
        }
        if (call.method_name() == "windowState") {
          flutter::EncodableMap state;
          state[flutter::EncodableValue("maximized")] =
              flutter::EncodableValue(IsZoomed(GetHandle()) != 0);
          result->Success(flutter::EncodableValue(state));
          return;
        }
        if (call.method_name() != "setTitleBarTheme") {
          result->NotImplemented();
          return;
        }
        const auto* const arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        const auto dark =
            arguments ? ReadInt(*arguments, "dark") : std::nullopt;
        const auto caption =
            arguments ? ReadInt(*arguments, "background") : std::nullopt;
        const auto text =
            arguments ? ReadInt(*arguments, "foreground") : std::nullopt;
        if (!dark || !caption || !text) {
          result->Error("Bad arguments",
                        "setTitleBarTheme needs dark, background and "
                        "foreground integers.");
          return;
        }
        title_bar_theme_ = TitleBarTheme{*dark != 0, ToColorRef(*caption),
                                         ToColorRef(*text)};
        UpdateTheme(GetHandle());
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
  if (flutter_controller_) {
    window_channel_ = nullptr;
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::UpdateTheme(HWND const window) {
  if (!title_bar_theme_) {
    Win32Window::UpdateTheme(window);
    return;
  }
  // Immersive dark mode also drives the caption button glyphs on Windows 10,
  // where the two colour attributes below are not understood and are ignored.
  const BOOL dark_mode = title_bar_theme_->dark ? TRUE : FALSE;
  DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_mode,
                        sizeof(dark_mode));
  COLORREF caption = title_bar_theme_->caption;
  COLORREF text = title_bar_theme_->text;
  DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &caption, sizeof(caption));
  DwmSetWindowAttribute(window, DWMWA_TEXT_COLOR, &text, sizeof(text));
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_SIZE: {
      // The app's caption bar shows a different glyph while maximized, so the
      // runner reports every maximize / restore it performs itself.
      const bool maximized = wparam == SIZE_MAXIMIZED;
      if (maximized != maximized_) {
        maximized_ = maximized;
        NotifyWindowState();
      }
      break;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::NotifyWindowState() {
  if (!window_channel_) {
    return;
  }
  flutter::EncodableMap arguments;
  arguments[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(maximized_);
  window_channel_->InvokeMethod(
      "stateChanged",
      std::make_unique<flutter::EncodableValue>(arguments));
}
