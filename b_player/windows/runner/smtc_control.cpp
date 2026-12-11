#include "smtc_control.h"

#include <windows.h>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Media.Control.h>

#include <string>
#include <vector>

// 通过 WinRT 的 GlobalSystemMediaTransportControlsSessionManager 枚举并控制
// 第三方播放器的系统媒体会话。
//
// 头文件用 Flutter 构建生成的 C++/WinRT 投影（flutter_assemble 产出到
// build/windows/x64/include/winrt/，见 runner CMakeLists 的 include 目录）。
// 该投影由 Flutter 工具链裁剪生成，方法名保持 MIDL 形态：
// manager.GetSessions()、session.GetPlaybackInfo()、statics.RequestAsync()，
// 与官方文档的属性式写法（Sessions/PlaybackInfo/Current）不同，改动时先看
// 这份头里有什么。
//
// 所有调用都发生在平台线程（STA，主循环有消息泵）。Try*Async 发起后即
// fire-and-forget，是否真的被对方执行由 Dart 侧轮询 sessions() 验证。

namespace {

using namespace winrt::Windows::Media::Control;
namespace wf = winrt::Windows::Foundation;

constexpr char kChannelName[] = "enode/smtc";

/// 会话管理器按需创建：RequestAsync 是异步工厂，轮询状态等它完成。
/// 首次调用在主线程阻塞最多约 1 秒；之后缓存复用。
GlobalSystemMediaTransportControlsSessionManager Manager() {
  static GlobalSystemMediaTransportControlsSessionManager manager = nullptr;
  if (manager) return manager;
  try {
    auto factory = winrt::get_activation_factory<
        GlobalSystemMediaTransportControlsSessionManager,
        IGlobalSystemMediaTransportControlsSessionManagerStatics>();
    auto operation = factory.RequestAsync();
    for (int i = 0; i < 100 && operation.Status() == wf::AsyncStatus::Started; i++) {
      Sleep(10);
    }
    if (operation.Status() == wf::AsyncStatus::Completed) {
      manager = operation.GetResults();
    }
  } catch (...) {
    // WinRT 工厂不可用（老系统/裁剪）：保持 nullptr，所有能力按不可用处理。
  }
  return manager;
}

/// 拉一份会话快照：id + 是否正在播放。
std::vector<std::pair<std::wstring, bool>> ListSessions() {
  std::vector<std::pair<std::wstring, bool>> result;
  auto manager = Manager();
  if (!manager) return result;
  try {
    auto sessions = manager.GetSessions();
    for (uint32_t i = 0; i < sessions.Size(); i++) {
      auto session = sessions.GetAt(i);
      const std::wstring id = std::wstring(session.SourceAppUserModelId());
      if (id.empty()) continue;
      bool playing = false;
      try {
        playing = session.GetPlaybackInfo().PlaybackStatus() ==
                  GlobalSystemMediaTransportControlsSessionPlaybackStatus::Playing;
      } catch (...) {
        // 播放态读不到就按「不在放」处理，不影响会话本身出现在列表里。
      }
      result.emplace_back(id, playing);
    }
  } catch (...) {
  }
  return result;
}

/// 按 id 找会话并发起 TryPauseAsync / TryPlayAsync。
/// 同一 AUMID 可能有多个会话（如浏览器多个标签页），逐个发命令。
/// 只要求「找到会话且调用发起成功」；命令是否被对方接受由 Dart 侧验证。
bool ControlSession(const std::wstring& id, bool pause) {
  auto manager = Manager();
  if (!manager) return false;
  bool found = false;
  try {
    auto sessions = manager.GetSessions();
    for (uint32_t i = 0; i < sessions.Size(); i++) {
      auto session = sessions.GetAt(i);
      if (std::wstring(session.SourceAppUserModelId()) != id) continue;
      // fire-and-forget：引用释放不取消异步本体；是否生效由 Dart 侧验证。
      auto operation = pause ? session.TryPauseAsync() : session.TryPlayAsync();
      found = true;
    }
  } catch (...) {
  }
  return found;
}

flutter::EncodableValue EncodeSessions() {
  flutter::EncodableList list;
  for (const auto& entry : ListSessions()) {
    flutter::EncodableMap item;
    // AppUserModelId 常规是 ASCII 包名；这里做正经 UTF-8 转换，避免窄化告警。
    item[flutter::EncodableValue("id")] = flutter::EncodableValue(
        winrt::to_string(entry.first));
    item[flutter::EncodableValue("playing")] = flutter::EncodableValue(entry.second);
    list.push_back(flutter::EncodableValue(std::move(item)));
  }
  return flutter::EncodableValue(std::move(list));
}

void HandleCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "sessions") {
    result->Success(EncodeSessions());
    return;
  }
  if (method == "pause" || method == "play") {
    const auto* args = std::get_if<std::string>(call.arguments());
    if (args == nullptr) {
      result->Error("bad_args", "id (string) required");
      return;
    }
    // id 是 UTF-8，且可能是非 ASCII 的 AUMID（如汽水音乐的「汽水音乐」）：
    // 必须整串解码成 UTF-16，逐字节转宽字符会永远匹配不上会话。
    std::wstring id;
    try {
      const winrt::hstring decoded = winrt::to_hstring(*args);
      id.assign(decoded.data(), decoded.size());
    } catch (...) {
      result->Error("bad_args", "id must be valid UTF-8");
      return;
    }
    result->Success(flutter::EncodableValue(ControlSession(id, method == "pause")));
    return;
  }
  result->NotImplemented();
}

}  // namespace

void RegisterSmtcChannel(flutter::BinaryMessenger* messenger) {
  // 通道与进程同生命周期，有意不释放；std::function 要求可拷贝，
  // 所以 lambda 只能捕获裸指针，不能把 unique_ptr 移进去。
  auto* channel = new flutter::MethodChannel<flutter::EncodableValue>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [channel](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        HandleCall(call, std::move(result));
      });
}
