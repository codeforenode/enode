#include "flutter_window.h"

#include <optional>

#include <commctrl.h>
#include <uiautomation.h>

#include "flutter/generated_plugin_registrant.h"
#include "desktop_multi_window/desktop_multi_window_plugin.h"
#include "smtc_control.h"

namespace {

// Subclass ID for the accessibility filter; arbitrary but stable per window.
constexpr UINT_PTR kA11ySubclassId = 0x656E6F6465ULL;  // "enode"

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
  // 点歌插播要控制外部播放器（SMTC）：只挂主引擎，投放窗不需要。
  RegisterSmtcChannel(flutter_controller_->engine()->messenger());
  // 投放窗是插件另起的引擎，方法通道不共享，必须在这里替每个新引擎补一次插件注册。
  DesktopMultiWindowSetWindowCreatedCallback([](void* controller) {
    auto* flutter_view_controller =
        reinterpret_cast<flutter::FlutterViewController*>(controller);
    RegisterPlugins(flutter_view_controller->engine());
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Flutter 3.44.8 引擎在按需构建无障碍语义树后，命中测试存在
  // release-only 访问违例（flutter/flutter#195653，生产环境实崩）。
  // 屏蔽视图窗口上的 MSAA/UIA 查询，让引擎不启用语义树即可绕开。
  // 需要（或想排查）读屏支持时设 ENODE_A11Y=1 恢复原有行为。
  if (!ShouldBlockAccessibility()) {
    HWND view_hwnd = flutter_controller_->view()->GetNativeWindow();
    SetWindowSubclass(view_hwnd, &FlutterWindow::AccessibilityWndProc,
                      kA11ySubclassId, 0);
  }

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
    HWND view_hwnd = flutter_controller_->view()->GetNativeWindow();
    RemoveWindowSubclass(view_hwnd, &FlutterWindow::AccessibilityWndProc,
                         kA11ySubclassId);
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

bool FlutterWindow::ShouldBlockAccessibility() {
  char value[8] = {};
  const DWORD length =
      GetEnvironmentVariableA("ENODE_A11Y", value, sizeof(value));
  return length > 0 && length < sizeof(value) && value[0] == '1';
}

LRESULT FlutterWindow::AccessibilityWndProc(HWND hwnd, UINT message,
                                            WPARAM wparam, LPARAM lparam,
                                            UINT_PTR subclass_id,
                                            DWORD_PTR ref_data) noexcept {
  if (message == WM_GETOBJECT) {
    // Only the lower 32 bits of lparam hold the object id; Windows sometimes
    // sign-extends it (see the engine's own OnGetObject parsing).
    const DWORD obj_id = static_cast<DWORD>(static_cast<DWORD_PTR>(lparam));
    // OBJID_CLIENT covers MSAA requests (AccessibleObjectFromPoint etc.).
    // UiaRootObjectId covers UI Automation root queries. Returning 0 tells
    // the caller this window provides no accessibility object, so Flutter
    // never receives the request that enables its semantics tree.
    if (obj_id == static_cast<DWORD>(OBJID_CLIENT) ||
        obj_id == static_cast<DWORD>(UiaRootObjectId)) {
      return 0;
    }
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
