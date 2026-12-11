#ifndef SMTC_CONTROL_H_
#define SMTC_CONTROL_H_

#include <flutter/binary_messenger.h>

// 外部播放器控制（SMTC）：枚举系统媒体会话、暂停/恢复第三方播放器
// （QQ音乐 / 网易云 / 汽水等都会注册 SMTC）。WinRT ABI 直调，见 smtc_control.cpp。
void RegisterSmtcChannel(flutter::BinaryMessenger* messenger);

#endif  // SMTC_CONTROL_H_
