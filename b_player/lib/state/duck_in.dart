import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../desktop/smtc.dart';
import '../l10n/l10n.dart';
import '../log.dart';

/// 点歌插播的「外部让位」控制器。
///
/// 用户不使用自建歌单、而是用 QQ音乐/网易云/汽水等外部播放器放歌时，
/// 点歌无法插进对方的播放队列——这里改为抢占音频输出：
/// 先通过 SMTC 暂停外部播放器，b_player 播完点播队列后再把它恢复回来。
/// 控制失败（会话不存在、对方不响应）时回调 [onFallbackNotice] 走托盘提醒。
class DuckInController {
  DuckInController({
    SmtcBridge? bridge,
    this.verifyDelay = const Duration(milliseconds: 600),
  }) : bridge = bridge ?? MethodChannelSmtcBridge();

  final SmtcBridge bridge;

  /// 暂停命令发出后等待对方生效的间隔，之后复查会话状态做验证。
  final Duration verifyDelay;

  /// 控制失败时的人可读提醒出口（托盘弹窗），由桌面宿主注入。
  void Function(String message)? onFallbackNotice;

  /// 插播时是否播过场提示音；设置开关，由设置层推过来。
  bool announce = true;

  /// 被我们按下去的外部会话 id；空表示当前没有外部播放器处于让位状态。
  final List<String> _pausedIds = [];

  /// 是否已有外部播放器被暂停等待恢复（UI 可用于展示「结束后恢复 xx」）。
  bool get hasPausedSession => _pausedIds.isNotEmpty;

  /// 点播队列开始前调用：压住正在出声的外部播放器。
  ///
  /// 返回 true 表示发现外部播放器正在出声并做了让位尝试（无论暂停是否最终
  /// 生效，提示音等过场都应执行）；false 表示没有外部在响，无需任何过场。
  /// 所有正在出声的会话都会收到暂停命令——只压一个的话，其余播放器
  /// 会跟点播歌曲混着响。
  Future<bool> pauseExternal() async {
    if (_pausedIds.isNotEmpty) return true;
    final List<SmtcSession> sessions;
    try {
      sessions = await bridge.sessions();
    } catch (e) {
      EnodeLog.w('duckin', '枚举媒体会话失败，跳过外部让位', e);
      return false;
    }
    // 同一 AUMID 可能有多个会话（如浏览器多个标签页）；原生端按 id 会控制
    // 所有匹配会话，这里按 id 去重即可。
    final playing = {for (final s in sessions) if (s.playing) s.id}.toList();
    if (playing.isEmpty) return false;
    final accepted = <String>[];
    var failed = false;
    for (final id in playing) {
      var paused = false;
      try {
        paused = await bridge.pause(id);
      } catch (e) {
        EnodeLog.w('duckin', '暂停外部播放器失败 id=$id', e);
      }
      if (paused) {
        accepted.add(id);
        // 命令发出去了就要负责恢复：对方若没理会暂停，恢复命令对它也是空操作。
        _pausedIds.add(id);
      } else {
        failed = true;
        EnodeLog.w('duckin', '暂停命令没有送达 id=$id');
      }
    }
    await Future<void>.delayed(verifyDelay);
    final stillPlaying = await _playingIds();
    for (final id in accepted) {
      if (stillPlaying == null || stillPlaying.contains(id)) {
        failed = true;
        EnodeLog.w('duckin', '无法确认外部播放器已暂停 id=$id');
      } else {
        EnodeLog.i('duckin', '外部播放器已让位 id=$id');
      }
    }
    if (failed) _fallbackNotice(l10n.duckInPauseFailedNotice);
    return true;
  }

  /// 点播队列清空后调用：把让位的外部播放器恢复回来。
  ///
  /// 幂等：会话可能已被店员手动关掉或本来就在放，复查后再发恢复命令；
  /// 无论成败都清掉让位记录，避免下次恢复一个已经不存在的会话。
  Future<void> resumeExternal() async {
    final ids = List<String>.of(_pausedIds);
    _pausedIds.clear();
    if (ids.isEmpty) return;
    List<SmtcSession> sessions;
    try {
      sessions = await bridge.sessions();
    } catch (e) {
      EnodeLog.w('duckin', '恢复外部播放器：枚举会话失败', e);
      _fallbackNotice(l10n.duckInResumeFailedNotice);
      return;
    }
    final known = {for (final s in sessions) s.id};
    final accepted = <String>[];
    var failed = false;
    for (final id in ids) {
      if (!known.contains(id)) {
        EnodeLog.i('duckin', '外部播放器会话已消失，跳过恢复 id=$id');
        continue;
      }
      var resumed = false;
      try {
        resumed = await bridge.play(id);
      } catch (e) {
        EnodeLog.w('duckin', '恢复外部播放器失败 id=$id', e);
      }
      if (resumed) {
        accepted.add(id);
      } else {
        failed = true;
        EnodeLog.w('duckin', '恢复命令没有送达 id=$id');
      }
    }
    await Future<void>.delayed(verifyDelay);
    final nowPlaying = await _playingIds();
    for (final id in accepted) {
      if (nowPlaying == null || !nowPlaying.contains(id)) {
        failed = true;
        EnodeLog.w('duckin', '无法确认外部播放器已恢复 id=$id');
      } else {
        EnodeLog.i('duckin', '外部播放器已恢复 id=$id');
      }
    }
    if (failed) _fallbackNotice(l10n.duckInResumeFailedNotice);
  }

  /// 出声中的会话 id 快照；枚举失败返回 null（状态未知）。
  Future<Set<String>?> _playingIds() async {
    try {
      final sessions = await bridge.sessions();
      return {for (final s in sessions) if (s.playing) s.id};
    } catch (e) {
      EnodeLog.w('duckin', '验证媒体会话状态失败', e);
      return null;
    }
  }

  void _fallbackNotice(String message) {
    try {
      onFallbackNotice?.call(message);
    } catch (e) {
      EnodeLog.w('duckin', '降级提醒回调失败', e);
    }
  }
}

/// 插播前的过场提示音：独立的临时播放器，不占用主播放引擎。
///
/// 仅在主引擎（media_kit）已初始化的环境使用；提示音很短（约 1 秒），
/// 播完即完成，不在点播队列里留下任何痕迹。
class DuckInChime {
  Player? _player;

  /// 播一遍提示音并等待其结束；任何失败都按「已播完」处理，不阻塞开播。
  Future<void> play() async {
    final player = _player ??= Player();
    try {
      final inflight = Completer<void>();
      late final StreamSubscription<bool> sub;
      sub = player.stream.completed.listen((done) {
        if (done && !inflight.isCompleted) {
          inflight.complete();
          sub.cancel();
        }
      });
      await player.open(
        Media('asset:///assets/duck_in_chime.wav'),
        play: true,
      );
      await inflight.future.timeout(const Duration(seconds: 3), onTimeout: () {
        if (!inflight.isCompleted) inflight.complete();
      });
      await sub.cancel();
      await player.stop();
    } catch (e) {
      EnodeLog.w('duckin', '过场提示音播放失败，直接开播', e);
    }
  }

  Future<void> dispose() async {
    final player = _player;
    _player = null;
    await player?.dispose();
  }
}
