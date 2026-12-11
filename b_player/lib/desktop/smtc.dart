import 'dart:io';

import 'package:flutter/services.dart';

/// 一个外部播放器的系统媒体会话（SMTC）。
class SmtcSession {
  const SmtcSession({required this.id, required this.playing});

  /// 对方的 AppUserModelId（如 QQ音乐、网易云的包名）。控制与验证都用它。
  final String id;
  final bool playing;
}

/// 与原生层（windows/runner/smtc_control.cpp）的通道契约。
///
/// 测试注入 [SmtcBridge] 假实现；正式运行走 MethodChannel，
/// 通道不在（旧原生层/其他平台/测试环境）时一切按「没有会话」处理。
abstract class SmtcBridge {
  Future<List<SmtcSession>> sessions();
  Future<bool> pause(String id);
  Future<bool> play(String id);
}

class MethodChannelSmtcBridge implements SmtcBridge {
  static const _channel = MethodChannel('enode/smtc');

  @override
  Future<List<SmtcSession>> sessions() async {
    if (!Platform.isWindows) return const [];
    try {
      final raw = await _channel.invokeListMethod<Object?>('sessions');
      if (raw == null) return const [];
      return [
        for (final item in raw)
          if (item is Map)
            SmtcSession(
              id: item['id'] is String ? item['id'] as String : '',
              playing: item['playing'] == true,
            ),
      ].where((s) => s.id.isNotEmpty).toList(growable: false);
    } on MissingPluginException {
      // 原生层没挂上（不应发生）：按没有可控会话处理，走降级提醒。
      return const [];
    } on PlatformException {
      // WinRT 工厂拿不到等异常：同样按没有可控会话处理。
      return const [];
    }
  }

  @override
  Future<bool> pause(String id) => _control('pause', id);

  @override
  Future<bool> play(String id) => _control('play', id);

  Future<bool> _control(String method, String id) async {
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>(method, id) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
