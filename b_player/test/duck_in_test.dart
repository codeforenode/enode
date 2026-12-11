import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:b_player/desktop/smtc.dart';
import 'package:b_player/edge/config.dart';
import 'package:b_player/edge/library.dart';
import 'package:b_player/edge/player_engine.dart';
import 'package:b_player/edge/protocol.dart';
import 'package:b_player/state/app_state.dart';
import 'package:b_player/state/duck_in.dart';
import 'package:b_player/state/self_playlist.dart';

import 'l10n_harness.dart';

const _mqtt = MqttConfig(enabled: false);

/// 可编排的假 SMTC：会话列表、命令是否被接受、是否记录让位与恢复。
class _FakeBridge implements SmtcBridge {
  _FakeBridge(this._sessions);

  List<SmtcSession> _sessions;

  /// pause/play 返回 false 模拟命令发起失败。
  bool pauseSucceeds = true;
  bool playSucceeds = true;

  /// 恢复前会话消失（店员手动关掉了外部播放器）。
  bool sessionGoneOnResume = false;

  final List<String> paused = [];
  final List<String> played = [];

  SmtcSession? _find(String id) {
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return null;
  }

  @override
  Future<List<SmtcSession>> sessions() async =>
      sessionGoneOnResume ? const [] : [..._sessions];

  @override
  Future<bool> pause(String id) async {
    final session = _find(id);
    if (session == null || !pauseSucceeds) return false;
    paused.add(id);
    _sessions = [
      for (final s in _sessions)
        s.id == id ? SmtcSession(id: s.id, playing: false) : s,
    ];
    return true;
  }

  @override
  Future<bool> play(String id) async {
    final session = _find(id);
    if (session == null || sessionGoneOnResume || !playSucceeds) return false;
    played.add(id);
    _sessions = [
      for (final s in _sessions)
        s.id == id ? SmtcSession(id: s.id, playing: true) : s,
    ];
    return true;
  }
}

class _FakeSource extends MusicSource {
  _FakeSource(this.tracks);

  final List<Track> tracks;

  @override
  String get id => 'fake';

  @override
  String get kind => 'memory';

  @override
  String get label => '测试音源';

  @override
  Set<MusicSourceCapability> get capabilities => const {
        MusicSourceCapability.list,
        MusicSourceCapability.audio,
        MusicSourceCapability.lyric,
      };

  @override
  Future<List<String>> listTrackKeys() async => [for (final t in tracks) t.trackKey];

  @override
  Future<List<Track>> fetchTracks(List<String> keys) async => tracks;

  @override
  Future<Uri> audioUri(Track track) async =>
      Uri.parse('https://cdn.example/${track.trackKey.replaceAll(':', '_')}.mp3');

  @override
  Future<MusicLyric> lyric(Track track) async => const MusicLyric(lyric: '[00:00.00]测试');
}

class _FakeEngine implements AudioEngine {
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _error = StreamController<String>.broadcast();

  final List<Uri> opened = [];

  @override
  Stream<Duration> get positionStream => _position.stream;

  @override
  Stream<Duration> get durationStream => _duration.stream;

  @override
  Stream<bool> get completedStream => _completed.stream;

  @override
  Stream<String> get errorStream => _error.stream;

  @override
  Future<void> open(
    Uri uri, {
    bool autoplay = true,
    Map<String, String>? headers,
    Duration? start,
  }) async {
    opened.add(uri);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setVolume(double value) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    await _position.close();
    await _duration.close();
    await _completed.close();
    await _error.close();
  }
}

({AppState state, _FakeBridge bridge, _FakeEngine engine}) _build(
  _FakeBridge bridge,
) {
  final tracks = [
    Track(trackKey: 'fake:a', title: '甲', artist: 'A', durationMs: 3000, sourceId: 'fake'),
    Track(trackKey: 'fake:b', title: '乙', artist: 'B', durationMs: 4000, sourceId: 'fake'),
  ];
  final engine = _FakeEngine();
  final duckIn = DuckInController(bridge: bridge, verifyDelay: Duration.zero);
  final state = AppState(
    mqtt: _mqtt,
    library: Library([_FakeSource(tracks)], tracks: tracks),
    engine: engine,
    duckIn: duckIn,
  );
  // 测试没有 media_kit 原生层，过场提示音必须关掉。
  duckIn.announce = false;
  return (state: state, bridge: bridge, engine: engine);
}

Future<EnqueueResult> _enqueue(AppState state, String key) async {
  return await state.edge.enqueue(EnqueueRequest(trackKey: key, requestId: 'req-$key'));
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
    await pumpEventQueue();
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    useTraditionalChinese();
    debugDefaultTargetPlatformOverride = null;
  });

  test('外部播放器正在放歌时点歌：先让位，队列播空后自动恢复', () async {
    final bridge = _FakeBridge([const SmtcSession(id: 'qqmusic', playing: true)]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);

    final result = await _enqueue(h.state, 'fake:a');
    expect(result.accepted, isTrue);
    await _settle();

    expect(bridge.paused, ['qqmusic']);
    expect(h.state.duckIn.hasPausedSession, isTrue);
    expect(h.engine.opened, isNotEmpty, reason: '让位后点播歌曲应正常开播');

    h.state.skip();
    await _settle();
    expect(h.state.queue, isEmpty);
    expect(bridge.played, ['qqmusic'], reason: '队列清空后应把外部播放器叫回来');
    expect(h.state.duckIn.hasPausedSession, isFalse);
  });

  test('SMTC 暂停失败时走降级提醒，点播歌曲照常开播', () async {
    final bridge = _FakeBridge([const SmtcSession(id: 'qqmusic', playing: true)])
      ..pauseSucceeds = false;
    final h = _build(bridge);
    addTearDown(h.state.dispose);
    final notices = <String>[];
    h.state.duckIn.onFallbackNotice = notices.add;

    await _enqueue(h.state, 'fake:a');
    await _settle();

    expect(bridge.paused, isEmpty);
    expect(notices, isNotEmpty, reason: '控制失败必须提醒店员手动暂停');
    expect(h.engine.opened, isNotEmpty, reason: '插播不能因为外部让位失败而不播');
    expect(h.state.duckIn.hasPausedSession, isFalse);
  });

  test('没有外部媒体会话时不做让位动作，也不打扰店员', () async {
    final bridge = _FakeBridge(const []);
    final h = _build(bridge);
    addTearDown(h.state.dispose);
    final notices = <String>[];
    h.state.duckIn.onFallbackNotice = notices.add;

    await _enqueue(h.state, 'fake:a');
    await _settle();

    expect(bridge.paused, isEmpty);
    expect(notices, isEmpty);
    expect(h.engine.opened, isNotEmpty);
    expect(h.state.duckIn.hasPausedSession, isFalse);
  });

  test('自建列表与外部播放器同时出声时，点歌也让外部让位', () async {
    final bridge = _FakeBridge([const SmtcSession(id: 'qqmusic', playing: true)]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);
    final notices = <String>[];
    h.state.duckIn.onFallbackNotice = notices.add;

    h.state.createPlaylist('列表一', PlaylistMode.sequential);
    h.state.addToPlaylist('fake:a');
    h.state.startLocalPlayback();
    await _settle();
    expect(h.engine.opened, isNotEmpty);

    await _enqueue(h.state, 'fake:b');
    await _settle();

    expect(bridge.paused, ['qqmusic'], reason: '外部在响就要让位，否则会跟点播歌曲混着响');
    expect(notices, isEmpty);

    h.state.skip();
    await _settle();
    expect(bridge.played, ['qqmusic'], reason: '队列播空后外部播放器要恢复');
  });

  test('多个外部会话同时出声：全部让位，队列播空后全部恢复', () async {
    final bridge = _FakeBridge([
      const SmtcSession(id: 'qqmusic', playing: true),
      const SmtcSession(id: '汽水音乐', playing: true),
    ]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);

    await _enqueue(h.state, 'fake:a');
    await _settle();

    expect(bridge.paused, ['qqmusic', '汽水音乐']);
    expect(h.state.duckIn.hasPausedSession, isTrue);

    h.state.skip();
    await _settle();
    expect(bridge.played, ['qqmusic', '汽水音乐']);
    expect(h.state.duckIn.hasPausedSession, isFalse);
  });

  test('非 ASCII 会话 id（如汽水音乐）能正常让位和恢复', () async {
    final bridge = _FakeBridge([const SmtcSession(id: '汽水音乐', playing: true)]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);
    final notices = <String>[];
    h.state.duckIn.onFallbackNotice = notices.add;

    await _enqueue(h.state, 'fake:a');
    await _settle();

    expect(bridge.paused, ['汽水音乐']);
    expect(notices, isEmpty);

    h.state.skip();
    await _settle();
    expect(bridge.played, ['汽水音乐']);
    expect(notices, isEmpty);
  });

  test('恢复时外部会话已消失：静默跳过，不留残余让位记录', () async {
    final bridge = _FakeBridge([const SmtcSession(id: 'qqmusic', playing: true)]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);
    final notices = <String>[];
    h.state.duckIn.onFallbackNotice = notices.add;

    await _enqueue(h.state, 'fake:a');
    await _settle();
    expect(bridge.paused, ['qqmusic']);

    bridge.sessionGoneOnResume = true;
    h.state.skip();
    await _settle();

    expect(bridge.played, isEmpty);
    expect(notices, isEmpty, reason: '对方已退出不算失败，无需提醒');
    expect(h.state.duckIn.hasPausedSession, isFalse);
  });

  test('控制器单独使用：无让位记录时恢复是空操作', () async {
    final bridge = _FakeBridge(const []);
    final controller = DuckInController(bridge: bridge, verifyDelay: Duration.zero);
    await controller.resumeExternal();
    expect(bridge.played, isEmpty);
    expect(bridge.paused, isEmpty);
  });

  test('多首点歌只让位一次，恢复只在队列清空时发生', () async {
    final bridge = _FakeBridge([const SmtcSession(id: 'qqmusic', playing: true)]);
    final h = _build(bridge);
    addTearDown(h.state.dispose);

    await _enqueue(h.state, 'fake:a');
    await _settle();
    expect(bridge.paused, ['qqmusic']);

    await _enqueue(h.state, 'fake:b');
    await _settle();
    expect(bridge.paused, ['qqmusic'], reason: '队列非空时不重复让位');
    expect(bridge.played, isEmpty);
    expect(h.state.queue.length, 2);

    h.state.skip();
    await _settle();
    expect(bridge.played, isEmpty, reason: '队列还有一首，不该恢复');

    h.state.skip();
    await _settle();
    expect(bridge.played, ['qqmusic']);
  });
}
