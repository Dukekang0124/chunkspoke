import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/listening_audio.dart';
import 'package:chunkspoke_flutter/services/listening_player.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

/// F-1 磨耳朵实时主循环专项测试。
///
/// 构造原则（沿用项目既有范式，不新造测试基础设施）：
/// - `UnifiedVoiceService` 用真实类、真实 `_guard()` / `_delegate()` 委托链，
///   只把最底层 `UnifiedVoiceBackend` 换成可记录/可控的假实现；
/// - `VoiceSettings` 用内存 KV + `parseVoiceCatalogString` 构造的目录，
///   测试环境可构造 confirmed+active 目录，但**不改产品 assets/voice_catalog.json**；
/// - `TtsService` 用假 adapter，用来证明「旧发声路径一次都没被调用」；
/// - `ProgressService` 用 `:memory:` 的 sqflite ffi 库（项目既有范式）。

class _FakeTts implements TtsAdapter {
  int speakCalls = 0;
  int stopCalls = 0;

  @override
  Future<String?> getDefaultEngine() async => 'fake-tts';
  @override
  Future<List<String>> getEngines() async => const ['fake-tts'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => lang == 'en-US';
  @override
  Future<bool> setLanguage(String lang) async => true;
  @override
  Future<void> setEngine(String engine) async {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<int> speak(String text) async {
    speakCalls++;
    return 1;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// 可记录/可挂起/可失败的统一服务底层假实现。
/// `_delegate()` 只在门禁通过后才会调用本类的 `speakAndWait`，
/// 因此 `speakAndWaitTexts.length == 0` 就是 fail-closed 的直接证据。
class _RecordingBackend implements UnifiedVoiceBackend {
  final List<String> speakAndWaitTexts = [];
  final List<String> semanticKeys = [];
  final List<VoiceBinding?> bindings = [];
  final List<double?> rateFactors = [];

  /// 首次进入 `speakAndWait` 时完成，便于测试在「播放中」做暂停/退出。
  final Completer<void> firstCallStarted = Completer<void>();

  /// 挂起第一次发声，直到测试放行。
  Completer<UnifiedVoiceResult>? gate;

  /// 第 n 次（1-based）发声返回显式失败。
  int failAtCall = -1;
  String failureMessage = '顺序朗读失败';

  int stopCalls = 0;

  int get calls => speakAndWaitTexts.length;

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    speakAndWaitTexts.add(text);
    semanticKeys.add(semanticVoiceKey);
    bindings.add(binding);
    rateFactors.add(rateFactor);
    if (!firstCallStarted.isCompleted) firstCallStarted.complete();
    final g = gate;
    if (g != null) {
      gate = null;
      return g.future;
    }
    if (failAtCall == calls) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendFailure,
        message: failureMessage,
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    return UnifiedVoiceResult(
        ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async =>
      UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async =>
      UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// confirmed+active 的测试目录（仅测试环境构造，产品目录仍全 pending）。
String _confirmedCatalogRaw() => jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        {
          'id': 'v1_default',
          'label': 'V1 女声（默认）',
          'gender': 'female',
          'status': 'active',
          'license': {'status': 'confirmed'},
          'bindings': {
            'flutter_tts': {
              'engine': 'flutter_tts',
              'licenseStatus': 'confirmed',
            }
          },
        }
      ],
    });

/// pending+experimental 的测试目录，与产品 `VoiceCatalog.fallback()` / 真实目录同构。
String _pendingCatalogRaw() => jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        {
          'id': 'v1_default',
          'label': 'V1 女声（默认）',
          'gender': 'female',
          'status': 'experimental',
          'license': {'status': 'pending'},
          'bindings': {
            'flutter_tts': {
              'engine': 'flutter_tts',
              'licenseStatus': 'pending',
            }
          },
        }
      ],
    });

ListeningArticle _article({String id = 'F1-A', String levelKey = 'B1'}) =>
    ListeningArticle(
      id: id,
      title: 'F-1 test article',
      scene: 'test',
      sceneLabel: '测试',
      summaryCN: '',
      updatedAt: '2026-12-16',
      audioUrl: '',
      collectLimit: 8,
      levelRaw: levelKey,
      level: ListeningLevel.parse(levelKey) ?? ListeningLevel.b1,
      sentences: const [],
    );

/// 构造 live（实时降级）播放计划：主循环文本来自 `sentences[i].text`。
ListeningAudioPlan _livePlan(
    ListeningArticle article, List<String> texts) {
  var ms = 0;
  final sentences = <ListeningSentenceAudio>[];
  final items = <ListeningPlaybackItem>[];
  for (var i = 0; i < texts.length; i++) {
    final dur = estimateLiveSentenceMs(texts[i]);
    sentences.add(ListeningSentenceAudio(
        id: 's$i', text: texts[i], path: null, startMs: ms, endMs: ms + dur));
    items.add(ListeningPlaybackItem(
        kind: ListeningPlaybackKind.sentence,
        sentenceIndex: i,
        id: 's$i',
        text: texts[i],
        path: null,
        startMs: ms,
        endMs: ms + dur));
    ms += dur;
  }
  return ListeningAudioPlan(
    article: article,
    sentences: sentences,
    items: items,
    voiceKey: 'sys:test',
    source: ListeningAudioSource.live,
    precise: false,
  );
}

class _Harness {
  late final ProgressService progress;
  late final _FakeTts fakeTts;
  late final TtsService tts;
  late final _RecordingBackend backend;
  late final UnifiedVoiceService voice;
  late final ListeningPlayerController controller;
  final List<String> notices = [];
  final List<Map<String, dynamic>> events = [];

  static Future<_Harness> create({
    String Function()? catalogRaw,
    bool offlinePackReady = true,
    bool injectUnifiedVoice = true,
    List<String> texts = const ['First sentence.', 'Second sentence.', 'Third sentence.'],
    ListeningArticle? article,
  }) async {
    final h = _Harness();
    h.progress = ProgressService(db: AppDatabase(path: ':memory:'));
    await h.progress.init();
    h.fakeTts = _FakeTts();
    h.tts = TtsService(adapter: h.fakeTts);
    await h.tts.init();
    expect(h.tts.status, TtsStatus.ready,
        reason: 'liveSystemReady 依赖旧 TTS 状态，须先就位');
    h.backend = _RecordingBackend();
    final catalog =
        parseVoiceCatalogString(catalogRaw != null ? catalogRaw() : _confirmedCatalogRaw());
    final kv = <String, String>{};
    final settings = VoiceSettings(
      catalog: catalog,
      readKv: (k) async => kv[k],
      writeKv: (k, v) async => kv[k] = v,
    );
    await settings.init();
    h.voice = UnifiedVoiceService(
      settings: settings,
      catalog: catalog,
      offlinePackReady: () => offlinePackReady,
      backend: h.backend,
      onEvent: (event, params) => h.events.add({
        'event': event,
        ...params,
      }),
    );
    final a = article ?? _article();
    h.controller = ListeningPlayerController(
      progress: h.progress,
      tts: h.tts,
      article: a,
      unifiedVoice: injectUnifiedVoice ? h.voice : null,
    )..onNotice = h.notices.add;
    // 不调用 open()：精确 WAV 队列属 S1-D，本专项只覆盖实时主循环。
    h.controller.plan = _livePlan(a, texts);
    h.controller.phase = ListeningPlayerPhase.ready;
    return h;
  }

  void replacePlan(List<String> texts) {
    controller.plan = _livePlan(controller.article, texts);
  }

  List<Map<String, dynamic>> eventsNamed(String name) =>
      events.where((e) => e['event'] == name).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('静态锚：实时主循环真实委托（修复前必失败）', () {
    test('不再出现旧 tts.speakAndWait 发声调用，且存在 UVS.speakAndWait(article)',
        () {
      final src = File('lib/services/listening_player.dart').readAsStringSync();
      expect(src.contains('tts.speakAndWait('), isFalse,
          reason: 'F-1：磨耳朵实时主循环不得直连旧 TtsService');
      expect(src.contains('voice.speakAndWait('), isTrue,
          reason: 'F-1：必须真实调用 UnifiedVoiceService.speakAndWait');
      expect(src.contains('VoicePurpose.article'), isTrue,
          reason: '必须声明磨耳朵/文章语义 purpose');
      expect(src.contains('levelKey: article.level.key'), isTrue,
          reason: '场景轴 levelKey 需传入统一服务');
      expect(src.contains('?? tts.speakAndWait'), isFalse,
          reason: '不得用旧服务做静默 fallback');
      expect(src.contains('unifiedVoice?.stop()'), isTrue,
          reason: '停止/释放须委托统一服务');
    });
  });

  group('磨耳朵实时主循环 · 播放行为', () {
    test('1 正常播放：逐句串行委托统一服务，显式结果驱动完听', () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      expect(h.controller.canPlay, isTrue);

      await h.controller.togglePlay();

      expect(h.backend.speakAndWaitTexts,
          ['First sentence.', 'Second sentence.', 'Third sentence.']);
      expect(h.controller.completed, isTrue);
      expect(h.controller.livePlaying, isFalse);
      expect(h.notices, isEmpty);
      // 真实委托证据：purpose=article、语义键、binding 来自目录、成功事件 3 条。
      final speaks = h.eventsNamed('voice_speak');
      expect(speaks.length, 3);
      for (final e in speaks) {
        expect(e['purpose'], 'article');
        expect(e['semanticKey'], 'semantic:v1_default');
        expect(e['success'], isTrue);
      }
      expect(h.backend.bindings.every((b) => b?.engine == 'flutter_tts'),
          isTrue);
      expect(h.backend.semanticKeys,
          List.filled(3, 'semantic:v1_default'));
      // 旧发声路径零调用（init 只允许调用检测/参数接口，不允许 speak）。
      expect(h.fakeTts.speakCalls, 0);
    });

    test('2 播放暂停：token 失效，挂起的句子返回后不再继续下一句', () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      final gate = Completer<UnifiedVoiceResult>();
      h.backend.gate = gate;

      final playing = h.controller.togglePlay();
      await h.backend.firstCallStarted.future;
      expect(h.controller.livePlaying, isTrue);

      await h.controller.pause();
      expect(h.controller.livePlaying, isFalse);
      expect(h.backend.stopCalls, greaterThanOrEqualTo(1));

      gate.complete(const UnifiedVoiceResult(ok: true));
      await playing;

      expect(h.backend.calls, 1, reason: '暂停后不得继续读第二句');
      expect(h.controller.currentIndex, 0);
      expect(h.controller.completed, isFalse);
      expect(h.notices, isEmpty);
      expect(h.fakeTts.speakCalls, 0);
    });

    test('3 暂停后继续：从当前句恢复，仍走统一服务且串行不乱序', () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      final gate = Completer<UnifiedVoiceResult>();
      h.backend.gate = gate;
      final first = h.controller.togglePlay();
      await h.backend.firstCallStarted.future;
      await h.controller.pause();
      gate.complete(const UnifiedVoiceResult(ok: true));
      await first;

      await h.controller.togglePlay();

      expect(h.backend.speakAndWaitTexts, [
        'First sentence.',
        'First sentence.',
        'Second sentence.',
        'Third sentence.',
      ]);
      expect(h.controller.completed, isTrue);
      expect(h.controller.livePlaying, isFalse);
      expect(h.fakeTts.speakCalls, 0);
    });

    test('4 停止播放：_stopLive 委托 UVS.stop，不残留发声', () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      final gate = Completer<UnifiedVoiceResult>();
      h.backend.gate = gate;
      final playing = h.controller.togglePlay();
      await h.backend.firstCallStarted.future;

      await h.controller.pause();
      final stopsBefore = h.backend.stopCalls;
      expect(stopsBefore, greaterThanOrEqualTo(1));
      gate.complete(const UnifiedVoiceResult(ok: true));
      await playing;

      await Future<void>.delayed(Duration.zero);
      expect(h.backend.calls, 1, reason: '停止后不得继续发声');
      expect(h.controller.livePlaying, isFalse);
      expect(h.backend.stopCalls, stopsBefore);
      expect(h.fakeTts.speakCalls, 0);
      // 跳转后的重新朗读也必须走统一服务。
      await h.controller.next();
      await Future<void>.delayed(Duration.zero);
      expect(h.controller.currentIndex, 1);
    });

    test('5 连续播放：完听后再播从头开始，_liveToken 防并发', () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      await h.controller.togglePlay();
      expect(h.controller.completed, isTrue);

      await h.controller.togglePlay();
      expect(h.backend.calls, 6);
      expect(h.backend.speakAndWaitTexts.take(3).toList(),
          h.backend.speakAndWaitTexts.skip(3).take(3).toList());
      expect(h.controller.currentIndex, 2);
      expect(h.controller.completed, isTrue);
      expect(h.fakeTts.speakCalls, 0);
    });

    test('6 切换文章或文本：主循环按当前 plan 的句子索引取文本', () async {
      final h = await _Harness.create(
        article: _article(id: 'F1-B', levelKey: 'A1'),
      );
      addTearDown(() => h.controller.dispose());
      h.replacePlan(['New alpha.', 'New beta.']);
      await h.controller.seekToSentence(1);
      expect(h.controller.currentIndex, 1);

      await h.controller.togglePlay();
      expect(h.backend.speakAndWaitTexts, ['New beta.']);
      expect(h.controller.article.id, 'F1-B');
      expect(h.eventsNamed('voice_speak').single['purpose'], 'article');
      expect(h.backend.semanticKeys, ['semantic:v1_default']);
      expect(h.fakeTts.speakCalls, 0);
    });
  });

  group('磨耳朵实时主循环 · 失败与 fail-closed', () {
    test('7 播放失败：显式错误码原因，停止循环，不静默回落到旧 TtsService',
        () async {
      final h = await _Harness.create();
      addTearDown(() => h.controller.dispose());
      h.backend.failAtCall = 2;

      await h.controller.togglePlay();

      expect(h.backend.calls, 2);
      expect(h.controller.livePlaying, isFalse);
      expect(h.controller.completed, isFalse);
      expect(h.controller.currentIndex, 1, reason: '停在失败句，不越句继续');
      expect(h.notices.length, 1);
      expect(h.notices.single, contains('实时朗读失败：顺序朗读失败'));
      expect(h.eventsNamed('voice_speak').last['success'], isFalse);
      expect(h.fakeTts.speakCalls, 0, reason: '不得回落到旧系统 TTS 发声');
    });

    test('8 资源未准备好：readiness=needsDownload，backend 调用 0 次', () async {
      final h = await _Harness.create(offlinePackReady: false);
      addTearDown(() => h.controller.dispose());
      expect(h.voice.readiness, VoiceReadiness.needsDownload);
      expect(h.voice.canSpeak, isFalse);

      await h.controller.togglePlay();

      expect(h.backend.calls, 0, reason: 'readiness 未就绪时不得委托任何 backend');
      expect(h.controller.livePlaying, isFalse);
      final blocked = h.eventsNamed('voice_speak_blocked');
      expect(blocked.length, 1);
      expect(blocked.single['reason'], 'resourceUnavailable');
      expect(h.notices.single, contains('音色资源尚未下载'));
      expect(h.fakeTts.speakCalls, 0);
    });

    test('9 授权状态 pending：_guard 拦截，backend 调用 0 次', () async {
      final h = await _Harness.create(catalogRaw: () => _pendingCatalogRaw());
      addTearDown(() => h.controller.dispose());
      expect(h.voice.readiness, VoiceReadiness.unsupported);
      expect(h.voice.canSpeak, isFalse);
      expect(h.voice.lastErrorCode, UnifiedVoiceErrorCode.none);

      await h.controller.togglePlay();

      expect(h.backend.calls, 0, reason: 'pending 授权 fail-closed');
      expect(h.voice.lastErrorCode, UnifiedVoiceErrorCode.pendingLicense);
      final blocked = h.eventsNamed('voice_speak_blocked');
      expect(blocked.length, 1);
      expect(blocked.single['reason'], 'pendingLicense');
      expect(h.notices.single, contains('该音色授权尚未确认'));
      expect(h.controller.livePlaying, isFalse);
      expect(h.fakeTts.speakCalls, 0);
    });

    test('9b 未注入统一服务：显式 backendUnavailable，不绕过门禁', () async {
      final h = await _Harness.create(injectUnifiedVoice: false);
      addTearDown(() => h.controller.dispose());

      await h.controller.togglePlay();

      expect(h.backend.calls, 0);
      expect(h.notices.single, contains('统一语音服务未装配'));
      expect(h.controller.livePlaying, isFalse);
      expect(h.fakeTts.speakCalls, 0, reason: '绝不以旧 TtsService 顶替发声');
    });
  });

  group('磨耳朵实时主循环 · 生命周期', () {
    test('10 播放过程中退出页面：dispose 使 token 失效并委托 UVS.stop',
        () async {
      final h = await _Harness.create();
      final gate = Completer<UnifiedVoiceResult>();
      h.backend.gate = gate;
      final playing = h.controller.togglePlay();
      await h.backend.firstCallStarted.future;
      expect(h.controller.livePlaying, isTrue);

      h.controller.dispose();
      expect(h.backend.stopCalls, greaterThanOrEqualTo(1));

      gate.complete(const UnifiedVoiceResult(ok: true));
      await playing;
      await Future<void>.delayed(Duration.zero);

      expect(h.backend.calls, 1, reason: '退出后不得继续读下一句');
      // 既有产品行为：dispose 只做 `_liveToken++` 使循环退出，不复位
      // `_livePlaying` 标志；本阶段不改该语义，只登记证据（见报告未解决项）。
      expect(h.notices, isEmpty, reason: '退出不应误报播放失败');
      expect(h.fakeTts.speakCalls, 0);
      expect(h.fakeTts.stopCalls, greaterThanOrEqualTo(1),
          reason: '旧引擎句柄仍需幂等释放');
    });
  });
}
