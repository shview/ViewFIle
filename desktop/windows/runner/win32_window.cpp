#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>
#include <windowsx.h>

#include <cstdarg>
#include <cstdio>
#include <algorithm>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

// The app draws its own title bar: the client area covers the whole window and
// Flutter paints a caption strip along the top. These numbers must match the
// Dart side (`_captionHeight`, `_captionButtonWidth * 3` in lib/main.dart):
//   * the strip is handed to the system as HTCAPTION, so dragging, double-click
//     to maximize and Aero Snap keep working without any Dart gesture code;
//   * the window buttons live inside the strip, so that strip of the top-right
//     corner stays HTCLIENT and Flutter receives the clicks.
// Both are logical (96 dpi) pixels and scaled for the window's DPI below.
constexpr int kCaptionHeightDips = 40;
constexpr int kCaptionButtonsWidthDips = 138;  // 3 × 46

// 标题条的两次按下：自己判双击（详见 WM_NCLBUTTONDOWN），拖动仍交给系统的移动循环。

// Thickness of the invisible resize border that replaces the removed frame.
int ResizeFrame(HWND window) {
  const UINT dpi = GetDpiForWindow(window);
  return GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) +
         GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

// 诊断日志：设了 VIEWFILE_WINDOW_LOG 环境变量才写文件，生产环境完全不参与。
// 命中测试与标题条消息的现场（鼠标屏幕坐标、换算出的客户区坐标、返回码）。
void WindowLog(const char* fmt, ...) {
  static FILE* file = nullptr;
  static bool checked = false;
  if (!checked) {
    checked = true;
    wchar_t path[MAX_PATH];
    if (GetEnvironmentVariableW(L"VIEWFILE_WINDOW_LOG", path, MAX_PATH) > 0) {
      FILE* opened = nullptr;
      if (_wfopen_s(&opened, path, L"a") == 0) {
        file = opened;
      }
    }
  }
  if (file == nullptr) {
    return;
  }
  SYSTEMTIME now;
  GetLocalTime(&now);
  fprintf(file, "%02d:%02d:%02d.%03d ", now.wHour, now.wMinute, now.wSecond,
          now.wMilliseconds);
  va_list args;
  va_start(args, fmt);
  vfprintf(file, fmt, args);
  va_end(args);
  fprintf(file, "\n");
  fflush(file);
}
int ScaledDips(HWND window, int dips) {
  return MulDiv(dips, static_cast<int>(GetDpiForWindow(window)), 96);
}
// 标题条上的按下：自己判双击、自己起移动（系统给的命中码在最大化状态下不可靠）。
enum class CaptionAction { kNone, kToggleZoom, kMove };

CaptionAction StartCaptionDrag(HWND window, LPARAM lparam) {
  const POINT screen_point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
  POINT client_point = screen_point;
  ScreenToClient(window, &client_point);
  RECT client;
  GetClientRect(window, &client);
  const int caption = ScaledDips(window, kCaptionHeightDips);
  const int buttons = ScaledDips(window, kCaptionButtonsWidthDips);
  // 没最大化时把拖动留给系统（DefWindowProc 的标题条处理，实测可用）；这里只接最大化。
  if (!IsZoomed(window)) {
    return CaptionAction::kNone;
  }

  if (client_point.y < 0 || client_point.y >= caption || client_point.x < 0 ||
      client_point.x >= client.right - buttons) {
    return CaptionAction::kNone;
  }

  // 双击判定：同一位置、在系统双击时间内。窗口类加了 CS_DBLCLKS，但非客户区的
  // 双击消息在移动循环里会被吞掉，所以自己记时间更可靠。
  static DWORD last_click_at = 0;
  static POINT last_click_point = {0, 0};
  const DWORD now = GetTickCount();
  const bool double_click =
      now - last_click_at <= static_cast<DWORD>(GetDoubleClickTime()) &&
      abs(screen_point.x - last_click_point.x) <= GetSystemMetrics(SM_CXDOUBLECLK) &&
      abs(screen_point.y - last_click_point.y) <= GetSystemMetrics(SM_CYDOUBLECLK);
  last_click_at = now;
  last_click_point = screen_point;
  if (double_click) {
    WindowLog("caption double click -> toggle zoom");
    PostMessage(window, WM_SYSCOMMAND, IsZoomed(window) ? SC_RESTORE : SC_MAXIMIZE, 0);
    return CaptionAction::kToggleZoom;
  }

  if (IsZoomed(window)) {
    // 拖已最大化的窗口：先按光标在窗口里的相对位置还原，再交给系统的移动循环。
    // 系统自己的「拖最大化标题条还原」在这里没生效过。
    RECT maximized;
    GetWindowRect(window, &maximized);
    const int zoomed_width =
        std::max(1, static_cast<int>(maximized.right - maximized.left));
    const int zoomed_height =
        std::max(1, static_cast<int>(maximized.bottom - maximized.top));
    const double fx =
        static_cast<double>(screen_point.x - maximized.left) / zoomed_width;
    const double fy =
        static_cast<double>(screen_point.y - maximized.top) / zoomed_height;
    ShowWindow(window, SW_RESTORE);
    RECT restored;
    GetWindowRect(window, &restored);
    const int width = restored.right - restored.left;
    const int height = restored.bottom - restored.top;
    SetWindowPos(window, nullptr,
                 screen_point.x - static_cast<int>(fx * static_cast<double>(width)),
                 screen_point.y - static_cast<int>(fy * static_cast<double>(height)),
                 0, 0, SWP_NOSIZE | SWP_NOZORDER);
    WindowLog("restored for drag: fx=%.2f fy=%.2f w=%d h=%d", fx, fy, width, height);
  }
  WindowLog("caption down -> system move loop");
  SendMessage(window, WM_SYSCOMMAND, SC_MOVE | 0x0002, lparam);
  return CaptionAction::kMove;
}


constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      Scale(origin.x, scale_factor), Scale(origin.y, scale_factor),
      Scale(size.width, scale_factor), Scale(size.height, scale_factor),
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_, SW_SHOWNORMAL);
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_NCCALCSIZE: {
      if (wparam != TRUE) {
        break;
      }
      // Hand the whole window to the client area: there is no native caption
      // any more, the app paints one. The frame is left to DWM for shadows.
      NCCALCSIZE_PARAMS* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      if (IsZoomed(hwnd)) {
        // A maximized window would otherwise cover the taskbar; keep the frame
        // thickness as padding, exactly like a native maximized window.
        const int frame = ResizeFrame(hwnd);
        params->rgrc[0].left += frame;
        params->rgrc[0].right -= frame;
        params->rgrc[0].top += frame;
        params->rgrc[0].bottom -= frame;
      }
      return 0;
    }

    case WM_GETMINMAXINFO: {
      // Keep the layout from collapsing: the sidebar turns into a rail below
      // 900 dips, so this still leaves room for the compact layout.
      MINMAXINFO* info = reinterpret_cast<MINMAXINFO*>(lparam);
      info->ptMinTrackSize.x = ScaledDips(hwnd, 640);
      info->ptMinTrackSize.y = ScaledDips(hwnd, 480);
      return 0;
    }

    case WM_NCHITTEST: {
      // 自己算，不先问 DefWindowProc：窗口样式里还留着 WS_CAPTION，系统会把顶部条带
      // 判成标题栏或边缩放；最大化以后缩放无效，于是拖动和双击就全都失效了。
      POINT screen_point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      ScreenToClient(hwnd, &screen_point);
      RECT client;
      GetClientRect(hwnd, &client);
      // 客户区坐标：最大化时客户区相对窗口有 frame 的内缩，ScreenToClient 已经算进去了。
      const int x = screen_point.x;
      const int y = screen_point.y;
      LRESULT result = HTCLIENT;
      if (!IsZoomed(hwnd)) {
        const int frame = ResizeFrame(hwnd);
        const bool left = x < frame;
        const bool right = x >= client.right - frame;
        const bool top = y < frame;
        const bool bottom = y >= client.bottom - frame;
        if (top && left) result = HTTOPLEFT;
        else if (top && right) result = HTTOPRIGHT;
        else if (bottom && left) result = HTBOTTOMLEFT;
        else if (bottom && right) result = HTBOTTOMRIGHT;
        else if (left) result = HTLEFT;
        else if (right) result = HTRIGHT;
        else if (top) result = HTTOP;
        else if (bottom) result = HTBOTTOM;
      }
      // 拖动分成两条路走（都实测过）：
      //  * 没最大化时把标题条交给系统（HTCAPTION）——系统的标题条拖动和 Aero Snap 都可用；
      //  * 最大化时系统判命中不可靠（实测整条被判成按钮区/客户区），所以标题条保持
      //    HTCLIENT，由 Flutter 的 onPanStart 让原生还原并起一次系统移动循环，双击由
      //    onDoubleTap 切换最大化 / 还原。四边四角仍然返回上面的 HT*，缩放交给系统。
      if (!IsZoomed(hwnd) && y >= 0 && y < ScaledDips(hwnd, kCaptionHeightDips) &&
          x >= 0 && x < client.right - ScaledDips(hwnd, kCaptionButtonsWidthDips)) {
        result = HTCAPTION;
      }
      WindowLog("NCHITTEST raw=(%d,%d) client=(%d,%d) right=%d zoomed=%d -> %d",
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam), x, y,
                static_cast<int>(client.right), IsZoomed(hwnd),
                static_cast<int>(result));
      return result;
    }

    case WM_NCLBUTTONDOWN: {
      // 系统按窗口样式自己判的命中码不可靠（实测最大化以后它把标题条判成按钮区，
      // 拖动就没了），所以这里不看 wparam，按我们自己的坐标判：在标题条上就接管。
      const auto drag = StartCaptionDrag(hwnd, lparam);
      if (drag == CaptionAction::kToggleZoom) {
        return 0;
      }
      if (drag == CaptionAction::kMove) {
        return 0;
      }
      WindowLog("NCLBUTTONDOWN wparam=%d pt=(%d,%d) -> default", static_cast<int>(wparam),
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam));
      break;
    }

    case WM_NCLBUTTONDBLCLK: {
      WindowLog("NCLBUTTONDBLCLK wparam=%d pt=(%d,%d)", static_cast<int>(wparam),
                GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam));
      // 自绘标题条没有原生 caption，DefWindowProc 不会替我们把双击变成最大化，
      // 只能自己接：双击标题条 = 最大化 / 还原（和系统窗口一致）。
      if (wparam == HTCAPTION) {
        PostMessage(hwnd, WM_SYSCOMMAND, IsZoomed(hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
        return 0;
      }
      break;
    }

    case WM_ACTIVATE:
      if (child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  if (result == ERROR_SUCCESS) {
    BOOL enable_dark_mode = light_mode == 0;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                          &enable_dark_mode, sizeof(enable_dark_mode));
  }
}
