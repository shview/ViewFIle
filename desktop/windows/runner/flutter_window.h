#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <optional>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;
  void UpdateTheme(HWND const window) override;

 private:
  // Colours the app asked the native title bar to wear.
  struct TitleBarTheme {
    bool dark;
    COLORREF caption;
    COLORREF text;
  };

  std::optional<TitleBarTheme> title_bar_theme_;

  // Whether the window is currently maximized, mirrored to the app so its
  // caption bar can swap the maximize glyph for a restore one.
  bool maximized_ = false;

  // Pushes the current maximize / restore state to the app.
  void NotifyWindowState();

  // "viewfile/window": lets the app match the title bar to its own theme.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
