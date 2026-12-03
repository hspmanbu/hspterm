#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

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

// A modifier pressed while focus moves to another window leaves THIS thread's
// logical key state (GetKeyState) holding the key down: the physical KEYUP
// was delivered to the new foreground thread — or arrived while the engine
// was discarding input during the focus transition and was dropped — so no
// release ever reaches this thread again. After the focus returns, every key
// the Flutter engine forwards still carries the Alt modifier (the engine
// packs GetKeyState(VK_MENU/VK_LMENU/VK_RMENU)) and DefWindowProc menu
// handling behaves as if Alt were held, so the refocused window cannot be
// typed into until the user manually presses and releases Alt. The
// focus-boundary hooks below synthesize that release instead: on
// deactivation, on re-activation and on WM_SETFOCUS.
//
// The old GetAsyncKeyState "is the key physically up?" guard was removed on
// purpose: when the user keeps Alt physically down across the focus change
// (Alt+Tab, taskbar restore while Alt is still held) the guard skipped
// exactly the case whose later physical KEYUP then got lost, which is the
// residual stickiness users still saw after the previous WM_ACTIVATE fix.
// Synthesizing a KEYUP while the physical key is still down is safe: the real
// release later produces one redundant KEYUP that every layer treats as a
// no-op once the logical state is already up.
// [UNVERIFIED native/platform] authored and statically checked on Linux;
// needs a real Windows 11 machine to validate end to end.
bool IsKeyLogicallyDown(int key) {
  return (GetKeyState(key) & 0x8000) != 0;
}

// Sends one synthesized KEYUP per Alt key this thread's logical state holds
// down; when |direct_view| is not null, additionally posts the matching
// WM_SYSKEYUP straight to that window. VK_MENU plus both handed variants:
// Windows keeps separate state bits and the engine reads all three when
// packing Flutter modifiers.
void SynthesizeAltKeyups(HWND direct_view) {
  for (const int key : {VK_LMENU, VK_RMENU, VK_MENU}) {
    if (!IsKeyLogicallyDown(key)) {
      continue;
    }
    INPUT input = {};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = static_cast<WORD>(key);
    input.ki.dwFlags = KEYEVENTF_KEYUP;
    SendInput(1, &input, sizeof(input));
    if (direct_view != nullptr) {
      // SendInput is translated by the raw-input thread asynchronously, so it
      // only reaches |direct_view| if the OS focus is still there by the time
      // it is dispatched. The posted WM_SYSKEYUP is deterministic: this
      // thread's own message loop delivers it to the child view even after
      // the focus has moved on, and it is what actually clears the engine's
      // Dart-side modifier tracking. Best effort, so ignore the return value.
      // The high word mirrors a real Alt release: scan code, extended-key
      // flag (right Alt), context bit (Alt), previous state, transition.
      const WORD high = static_cast<WORD>(MapVirtualKeyW(key, MAPVK_VK_TO_VSC)) |
                        (key == VK_RMENU ? 0x0100 : 0) | 0xE000;
      PostMessage(direct_view, WM_SYSKEYUP, static_cast<WPARAM>(key),
                  MAKELPARAM(1, high));
    }
  }
}

// WM_ACTIVATE(WA_INACTIVE) path: while the keyboard focus still belongs to
// this thread (WM_KILLFOCUS completes the hand-off after WM_ACTIVATE),
// release any logically-held Alt BEFORE the delivery of input moves to the
// new foreground thread — the release then reaches this window's own child
// view, and the already-completed Alt+Tab / taskbar switch itself is
// unaffected. If the focus has already moved on, this is a no-op and the
// re-activation and WM_SETFOCUS hooks still clean up once the focus returns.
void ReleaseAltBeforeDeactivation() {
  const HWND focus = GetFocus();
  if (focus == nullptr) {
    return;
  }
  SynthesizeAltKeyups(focus);
}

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

// Clears a sticky Alt now (see IsKeyLogicallyDown above for the scenario):
// the injected KEYUP walks the real input queue, so — once keyboard focus
// sits in this thread — it also reaches the focused Flutter view as
// WM_SYSKEYUP and clears the engine's own modifier tracking. Call only when
// keyboard focus already sits in this thread, otherwise the synthesized
// event would be delivered to another window. Declared in win32_window.h so
// FlutterWindow's child-view subclass can run it again on WM_SETFOCUS.
// [UNVERIFIED native/platform] authored and statically checked on Linux;
// needs a real Windows 11 machine to validate.
void ReleaseStuckAlt() {
  if (GetFocus() == nullptr) {
    return;
  }
  SynthesizeAltKeyups(nullptr);
}

// Brings |window| to the foreground even when the Windows foreground lock
// would deny a plain SetForegroundWindow call from a non-foreground process.
// Windows licenses foreground changes to the process that received the last
// user input; by the time the runner handles a programmatic restore (the
// 'activate' channel entry), that license has typically been spent elsewhere
// and the plain call only flashes the taskbar. Attaching this thread to the
// current foreground thread's input queue (the canonical self-onto-foreground
// form; either direction ends up with one shared queue) makes Windows treat
// both threads as one input context, which re-licenses the activation. While
// attached, SetForegroundWindow runs first and BringWindowToTop /
// SetWindowPos(HWND_TOP) act as backstops; the queue is always detached again
// immediately afterwards — a lingering shared input queue would couple this
// thread's message pumping to another process. When attaching is impossible
// (no foreground window, own thread, or attach denied — e.g. an elevated or
// UWP foreground), the plain policy call remains as the fallback, preserving
// the previous behavior and its error reply.
// Deliberately NOT called from WM_ACTIVATE handling: attaching input queues
// while the activating thread is blocked mid-activation-sequence inside this
// window proc risks an input-queue deadlock, and fighting the deactivation is
// exactly the taskbar-steal bug 7496b12 fixed.
// [UNVERIFIED native/platform] authored and statically checked on Linux;
// needs a real Windows 11 machine to validate.
bool ForceForegroundWindow(HWND window) {
  if (window == nullptr) {
    return false;
  }
  if (IsIconic(window)) {
    ShowWindow(window, SW_RESTORE);
  }
  if (GetForegroundWindow() == window) {
    return true;
  }
  const HWND foreground = GetForegroundWindow();
  const DWORD foreground_thread =
      foreground != nullptr ? GetWindowThreadProcessId(foreground, nullptr) : 0;
  const DWORD current_thread = GetCurrentThreadId();
  if (foreground_thread != 0 && foreground_thread != current_thread &&
      AttachThreadInput(current_thread, foreground_thread, TRUE) != FALSE) {
    if (SetForegroundWindow(window) == FALSE) {
      BringWindowToTop(window);
    }
    if (GetForegroundWindow() != window) {
      SetWindowPos(window, HWND_TOP, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    }
    AttachThreadInput(current_thread, foreground_thread, FALSE);
    return GetForegroundWindow() == window;
  }
  return SetForegroundWindow(window) != FALSE;
}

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

    case WM_ACTIVATE:
      // Deactivation must leave focus untouched: SetFocus on the child view
      // here reactivates this window (SetFocus activates the focused child's
      // parent) and pulls it back to the top of the z-order, stealing the
      // activation Windows just handed to another window. The shell then
      // treats this app as if it still owned the foreground, so later taskbar
      // clicks no longer raise the window. Only redirect focus on actual
      // activation (same policy as the engine's HostWindow::HandleWindowActivation).
      if (LOWORD(wparam) == WA_INACTIVE) {
        // While the keyboard focus still belongs to this thread (WM_KILLFOCUS
        // completes the hand-off after WM_ACTIVATE), release any logically
        // held Alt BEFORE the input delivery moves to the new foreground
        // thread: the synthesized KEYUP plus the directly posted WM_SYSKEYUP
        // both reach this window's own child view, so both the thread key
        // state and the engine's Dart-side modifier tracking clear even
        // though the later physical Alt release goes to the new foreground
        // window. The already-completed Alt+Tab / taskbar switch is not
        // affected. The pinned Flutter engine (3.47, deb287481e) exposes no
        // embedder API to reset keyboard modifier state (WM_KILLFOCUS only
        // maps to a lifecycle event there), so the runner synthesizes the
        // events itself. [UNVERIFIED native/platform]
        ReleaseAltBeforeDeactivation();
      } else if (child_content_ != nullptr) {
        SetFocus(child_content_);
        // Only after focus moved into this thread: an Alt-up lost while
        // another window had focus (Alt+Tab, taskbar restore) leaves the
        // sticky state this clears, and the synthesized KEYUP is delivered to
        // the child view the line above just focused. The child view's
        // WM_SETFOCUS handler (FlutterWindow::ChildWindowProc) runs the same
        // release during that SetFocus; the duplicate KEYUPs are harmless
        // because a released Alt stays released. [UNVERIFIED native/platform]
        ReleaseStuckAlt();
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
