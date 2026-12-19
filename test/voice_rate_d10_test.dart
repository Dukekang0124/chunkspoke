// 阶段3：全产品语速归一（D10 双轴）专项测试。
//
// 测试分层（任务书 §七）：
//   A 纯函数计算测试      —— resolveVoiceRate / VoiceSpeed 适配层
//   B 参数传递测试        —— UVS._delegate → Backend 的 rateFactor、埋点同源
//   C Backend 参数应用测试 —— 真实 LegacyVoiceBackend → TtsService → 引擎裸 rate
//   D 业务链集成测试      —— 设置入口 → kv 持久化 → VoiceRatePolicy → UVS → 引擎
//   E 保护与生命周期      —— 精确 WAV / 授权 readiness / 暂停恢复停止退出
//
// 14 场景对齐：
//   1 默认语速 A1/D1；2 较慢 A2/D1；3 较快 A2/D1；4 重新进页面 D2；
//   5 重启仍生效 D3；6 跨业务域一致 D4；7 业务级特殊语速 D5；
//   8 切 V1/V3 音色 D6；9 旧配置迁移兼容 D7；10 非法越界 D8/A5/C6；
//   11 Backend 接收并应用 C1-C5/D9；12 精确 WAV 未破坏 E1；
//   13 pending / 资源不可用闸门 E2；14 暂停恢复停止退出 E3。
//
// 【真机实际听感测试】本文件不含此类用例，也不以 Mock 冒充。用户调整语速后
// 实际听感是否按统一规则改变，必须在 Android 真机上人工盲听验收（见阶段3报告
// 「遗留问题与后续依赖」）。本文件的全部断言止于「实际下发的引擎参数确实改变」。
//
// 构造原则沿用项目既有范式：UVS / LegacyVoiceBackend / TtsService /
// ProgressService / VoiceSettings 全用真实类，只把最底层引擎适配器与目录
// 换成测试环境可控的假实现；不改产品 assets/voice_catalog.json。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/hd_voice.dart';
import 'package:chunkspoke_flutter/services/listening_audio.dart';
import 'package:chunkspoke_flutter/services/listening_player.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/services/voice_speed.dart';

// ---------------------------------------------------------------- 测试替身

/// 可记录每次发声时刻真实引擎 rate 的 TTS 适配器（仿 tts_service_test 范式）。
class _RateAdapter implements TtsAdapter, TtsSynthAdapter, TtsAwaitAdapter {
  final List<double> rates = [];
  final List<double> rateAtSpeak = [];
  final List<double> rateAtAwait = [];
  final List<double> rateAtSynth = [];
  int speakCalls = 0;
  int stopCalls = 0;

  double get lastRate => rates.isEmpty ? -1 : rates.last;

  @override
  Future<String?> getDefaultEngine() async => 'com.google.android.tts';
  @override
  Future<List<String>> getEngines() async => const ['com.google.android.tts'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => lang == 'en-US';
  @override
  Future<bool> setLanguage(String lang) async => true;
  @override
  Future<void> setEngine(String engine) async {}
  @override
  Future<void> setSpeechRate(double rate) async => rates.add(rate);
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<int> speak(String text) async {
    speakCalls++;
    rateAtSpeak.add(lastRate);
    return 1;
  }

  @override
  Future<bool> synthesizeToFile(String text, String fileName) async {
    rateAtSynth.add(lastRate);
    return true;
  }

  @override
  Future<bool> speakAndWait(String text) async {
    rateAtAwait.add(lastRate);
    return true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// 高清服务测试替身：只覆盖 active / speak，记录 VITS speed；
/// 不启动真实 VITS isolate 与原生播放器。
class _RateHdService extends HdVoiceService {
  _RateHdService()
      : super(isEnabled: () => true, setEnabled: (_) async {});

  @override
  bool get active => true;

  double? lastSpeed;

  @override
  Future<bool> speak(String text, {double? speed}) async {
    lastSpeed = speed;
    return true;
  }
}

/// 记录 UVS 真正下发到 Backend 的 rateFactor（B 组「参数传递」证据）。
class _RateBackend implements UnifiedVoiceBackend {
  final List<double?> speakRates = [];
  final List<double?> waitRates = [];
  final List<double?> synthRates = [];
  final List<String> semanticKeys = [];
  int stopCalls = 0;

  /// 供 E3 暂停/退出测试挂起首次发声。
  final Completer<void> firstCallStarted = Completer<void>();
  Completer<UnifiedVoiceResult>? gate;

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    speakRates.add(rateFactor);
    semanticKeys.add(semanticVoiceKey);
    return UnifiedVoiceResult(
        ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    waitRates.add(rateFactor);
    semanticKeys.add(semanticVoiceKey);
    if (!firstCallStarted.isCompleted) firstCallStarted.complete();
    final g = gate;
    if (g != null) {
      gate = null;
      return g.future;
    }
    return UnifiedVoiceResult(
        ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    synthRates.add(rateFactor);
    return UnifiedVoiceResult(
        ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// confirmed+active 的测试目录（产品目录仍全 pending，不改动）。
String _catalogRaw({String license = 'confirmed', String status = 'active'}) =>
    jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        {
          'id': 'v1_default',
          'label': 'V1 女声（默认）',
          'gender': 'female',
          'status': status,
          'license': {'status': license},
          'bindings': {
            'flutter_tts': {
              'engine': 'flutter_tts',
              'licenseStatus': license,
            }
          },
        },
        {
          'id': 'v3_male',
          'label': 'V3 男声（可选）',
          'gender': 'male',
          'status': status,
          'license': {'status': license},
          'bindings': {
            'flutter_tts': {
              'engine': 'flutter_tts',
              'licenseStatus': license,
            }
          },
        },
      ],
    });

// ---------------------------------------------------------------- 装配夹具

/// 与 main.dart:101/127-140、main_e2e.dart:167-180 同源的装配。
class _Harness {
  late final ProgressService progress;
  late final _RateAdapter adapter;
  late final TtsService tts;
  late final VoiceCatalog catalog;
  late final VoiceSettings settings;
  late final UnifiedVoiceService voice;
  late final UnifiedVoiceBackend backend;
  final Map<String, String> settingsKv = {};
  final List<Map<String, dynamic>> events = [];
  Directory? _tmpDir;

  static Future<_Harness> create({
    String Function()? catalogRaw,
    bool offlinePackReady = true,
    bool realBackend = true,
    bool Function()? resourceFailed,
    bool injectRatePolicy = true,
    String? dbPath,
  }) async {
    final h = _Harness();
    // sqflite_common_ffi 下 ':memory:' 会跨实例共享同一库，导致档位在用例间串味；
    // 每个夹具用独立临时文件库，退出时清理（D3/D7 显式传 dbPath 复用同一库模拟重启）。
    final path = dbPath ?? () {
      h._tmpDir = Directory.systemTemp.createTempSync('d10_harness_');
      addTearDown(() {
        try {
          h._tmpDir!.deleteSync(recursive: true);
        } catch (_) {}
      });
      return '${h._tmpDir!.path}/progress.db';
    }();
    h.progress = ProgressService(db: AppDatabase(path: path));
    await h.progress.init();
    h.adapter = _RateAdapter();
    h.tts = TtsService(
      adapter: h.adapter,
      readProfile: () => VoiceProfile(speed: h.progress.ttsSpeed),
    );
    await h.tts.init();
    h.catalog = parseVoiceCatalogString(
        catalogRaw != null ? catalogRaw() : _catalogRaw());
    h.settings = VoiceSettings(
      catalog: h.catalog,
      readKv: (k) async => h.settingsKv[k],
      writeKv: (k, v) async => h.settingsKv[k] = v,
    );
    await h.settings.init();
    h.backend = realBackend
        ? LegacyVoiceBackend(tts: h.tts)
        : _RateBackend();
    // main.dart 同源的 D10 双轴策略：函数式现读，不用快照。
    final policy = VoiceRatePolicy(
      globalFactor: () => h.progress.ttsSpeed.factor,
      scenarioFactor: (levelKey) => levelKey == null
          ? null
          : h.progress.listening.speedOverrideFor(levelKey),
    );
    h.voice = UnifiedVoiceService(
      settings: h.settings,
      catalog: h.catalog,
      offlinePackReady: () => offlinePackReady,
      resourceFailed: resourceFailed,
      onEvent: (e, p) => h.events.add({'event': e, ...p}),
      backend: h.backend,
      ratePolicy: injectRatePolicy ? policy : null,
    );
    return h;
  }

  List<Map<String, dynamic>> eventsNamed(String name) =>
      events.where((e) => e['event'] == name).toList();

  /// 模拟设置页 `_setSpeed`：写 kv 并埋点，不改产品代码。
  Future<void> setSpeed(TtsSpeed s) async =>
      hSetSpeed(progress, s, events);
}

Future<void> hSetSpeed(ProgressService progress, TtsSpeed s,
    List<Map<String, dynamic>> events) async {
  if (progress.ttsSpeed == s) return;
  await progress.setTtsSpeed(s);
  events.add({
    'event': 'voice_speed',
    'speed': s.name,
  });
}

// ---------------------------------------------------------------- E3 夹具

ListeningArticle _article({String id = 'D10-A', String levelKey = 'A1'}) =>
    ListeningArticle(
      id: id,
      title: 'D10 rate test article',
      scene: 'test',
      sceneLabel: '测试',
      summaryCN: '',
      updatedAt: '2026-12-16',
      audioUrl: '',
      collectLimit: 8,
      levelRaw: levelKey,
      level: ListeningLevel.parse(levelKey) ?? ListeningLevel.a1,
      sentences: const [],
    );

ListeningAudioPlan _livePlan(ListeningArticle article, List<String> texts) {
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

class _LiveHarness {
  late final ProgressService progress;
  late final TtsService tts;
  late final _RateBackend backend;
  late final UnifiedVoiceService voice;
  late final ListeningPlayerController controller;
  late final Directory tmpDir;

  static Future<_LiveHarness> create() async {
    final h = _LiveHarness();
    h.tmpDir = Directory.systemTemp.createTempSync('d10_live_');
    addTearDown(() {
      try {
        h.tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    });
    h.progress =
        ProgressService(db: AppDatabase(path: '${h.tmpDir.path}/progress.db'));
    await h.progress.init();
    h.tts = TtsService(adapter: _RateAdapter());
    await h.tts.init();
    h.backend = _RateBackend();
    final catalog = parseVoiceCatalogString(_catalogRaw());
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
      offlinePackReady: () => true,
      backend: h.backend,
      ratePolicy: VoiceRatePolicy(
        globalFactor: () => h.progress.ttsSpeed.factor,
        scenarioFactor: (k) =>
            k == null ? null : h.progress.listening.speedOverrideFor(k),
      ),
    );
    final a = _article();
    h.controller = ListeningPlayerController(
      progress: h.progress,
      tts: h.tts,
      article: a,
      unifiedVoice: h.voice,
    );
    h.controller.plan =
        _livePlan(a, const ['First sentence.', 'Second sentence.']);
    h.controller.phase = ListeningPlayerPhase.ready;
    return h;
  }
}

// ---------------------------------------------------------------- 测试主体

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // ================================================================
  // A 纯函数计算测试
  // ================================================================
  group('A 纯函数计算测试 · D10 双轴规则与适配层映射', () {
    test('A1 默认语速：全局 1.0 / 场景空 → 1.0，五个 purpose 各自正确', () {
      for (final p in VoicePurpose.values) {
        final r = resolveVoiceRate(purpose: p, globalFactor: 1.0);
        expect(r.rate, 1.0, reason: '${p.name} 默认档不应制造静音或变速');
        expect(r.source,
            p == VoicePurpose.audition
                ? VoiceRateSource.fallback
                : VoiceRateSource.global,
            reason: 'audition 是 D10 标准试听例外');
        expect(r.purpose, p);
      }
      expect(VoiceSpeed.systemForRate(1.0), closeTo(0.22, 1e-9));
    });

    test('A2 慢档 0.75 / 快档 1.25：全局轴派生并映射到引擎裸参数', () {
      for (final (factor, sys, hd) in [
        (0.75, 0.165, VoiceSpeed.hdSlow),
        (1.0, 0.22, VoiceSpeed.hdNormal),
        (1.25, 0.275, VoiceSpeed.hdFast),
      ]) {
        final r = resolveVoiceRate(
            purpose: VoicePurpose.dynamicSpeech, globalFactor: factor);
        expect(r.rate, factor);
        expect(r.source, VoiceRateSource.global);
        expect(VoiceSpeed.systemForRate(r.rate!), closeTo(sys, 1e-9));
        expect(VoiceSpeed.hdForRate(r.rate!), hd);
      }
      expect(TtsSpeed.slow.factor, 0.75);
      expect(TtsSpeed.normal.factor, 1.0);
      expect(TtsSpeed.fast.factor, 1.25);
    });

    test('A3 场景轴仅 article/preGenerated 生效，其他 purpose 不读内容轴', () {
      for (final p in VoicePurpose.values) {
        final r = resolveVoiceRate(
          purpose: p,
          globalFactor: 0.75,
          scenarioFactor: 1.25,
        );
        final sceneAxis =
            p == VoicePurpose.article || p == VoicePurpose.preGenerated;
        expect(r.rate, sceneAxis ? 1.25 : (p == VoicePurpose.audition ? 1.0 : 0.75),
            reason: '${p.name} 场景轴归属不符 D10');
        expect(r.source,
            sceneAxis ? VoiceRateSource.scenario : (p == VoicePurpose.audition
                ? VoiceRateSource.fallback
                : VoiceRateSource.global));
      }
    });

    test('A4 listeningPick 归全局轴；audition 固定标准速率且不污染用户档位', () {
      final pick = resolveVoiceRate(
        purpose: VoicePurpose.listeningPick,
        globalFactor: 0.75,
        scenarioFactor: 1.25,
      );
      expect(pick.rate, 0.75);
      expect(pick.source, VoiceRateSource.global);
      expect(pick.isListeningPick, isTrue);

      // 显式覆盖、场景轴、全局轴都不能改变试听速率。
      final audition = resolveVoiceRate(
        purpose: VoicePurpose.audition,
        globalFactor: 0.75,
        scenarioFactor: 1.25,
        explicitFactor: 1.5,
      );
      expect(audition.rate, 1.0);
      expect(audition.source, VoiceRateSource.fallback);
      expect(audition.purpose, VoicePurpose.audition);
    });

    test('A5 非法 / 越界倍率回落：不制造静音，非法显式值不污染场景值', () {
      for (final bad in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
        0.0,
        -1.0,
        4.1,
      ]) {
        final r = resolveVoiceRate(
          purpose: VoicePurpose.article,
          globalFactor: 1.0,
          scenarioFactor: 1.25,
          explicitFactor: bad,
        );
        expect(r.rate, 1.25, reason: '非法显式 $bad 不应污染场景轴');
        expect(r.source, VoiceRateSource.scenario);
      }
      final fallback = resolveVoiceRate(
        purpose: VoicePurpose.dynamicSpeech,
        globalFactor: double.nan,
        scenarioFactor: 0,
      );
      expect(fallback.rate, 1.0);
      expect(fallback.source, VoiceRateSource.fallback);
    });

    test('A6 优先级：显式 > 场景 > 全局 > 默认；意图字段与 S1-A 兼容', () {
      final explicit = resolveVoiceRate(
        purpose: VoicePurpose.article,
        globalFactor: 0.75,
        scenarioFactor: 1.25,
        explicitFactor: 1.5,
      );
      expect(explicit.rate, 1.5);
      expect(explicit.source, VoiceRateSource.explicit);
      expect(
          resolveVoiceRate(
                  purpose: VoicePurpose.article,
                  globalFactor: 0.75,
                  scenarioFactor: 1.25)
              .source,
          VoiceRateSource.scenario);
      expect(
          resolveVoiceRate(
                  purpose: VoicePurpose.article, globalFactor: 0.75)
              .source,
          VoiceRateSource.global);
    });

    test('A7 normalizeRate 保持 S1-A 既有契约（非法回落 null）', () async {
      final h = await _Harness.create();
      expect(h.voice.normalizeRate(0.75, VoicePurpose.article).rate, 0.75);
      expect(h.voice.normalizeRate(null, VoicePurpose.dynamicSpeech).rate,
          isNull);
      expect(h.voice.normalizeRate(-1, VoicePurpose.listeningPick).rate, isNull);
    });
  });

  // ================================================================
  // B 参数传递测试（UVS → Backend）
  // ================================================================
  group('B 参数传递测试 · 统一计算结果真正进入播放调用', () {
    test('B1 speak 下发 intent.rate（全局轴），不是只进埋点', () async {
      final h = await _Harness.create(realBackend: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.slow);
      final result = await h.voice.speak('Hello');
      expect(result.ok, isTrue);
      expect(backend.speakRates.single, 0.75,
          reason: '阶段3前 UVS.speak 只传调用方显式 rate，intent 仅进埋点');
      expect(h.eventsNamed('voice_speak').single['rate'], 0.75);
      expect(h.eventsNamed('voice_speak').single['rateSource'], 'global');
    });

    test('B2 显式 rate 覆盖仍生效，source=explicit', () async {
      final h = await _Harness.create(realBackend: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.fast);
      await h.voice.speak('Hello', rate: 0.9);
      expect(backend.speakRates.single, 0.9);
      expect(h.eventsNamed('voice_speak').single['rateSource'], 'explicit');
    });

    test('B3 speakAndWait 下发场景轴 intent.rate（F-1 实时降级路径）', () async {
      final h = await _Harness.create(realBackend: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.slow);
      await h.progress.listening.setSpeedOverride('A1', 1.25);
      await h.voice.speakAndWait('Hello',
          purpose: VoicePurpose.article, levelKey: 'A1');
      expect(backend.waitRates.single, 1.25,
          reason: '磨耳朵实时降级必须用内容轴，与精确 WAV 一致');
      expect(h.eventsNamed('voice_speak').single['rateSource'], 'scenario');
    });

    test('B4 synthesizeToFile 下发 intent.rate，三种调用与埋点同源', () async {
      final h = await _Harness.create(realBackend: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.slow);
      await h.progress.listening.setSpeedOverride('B1', 1.25);
      await h.voice.synthesizeToFile('Hello', '/tmp/a.wav',
          purpose: VoicePurpose.preGenerated, levelKey: 'B1');
      expect(backend.synthRates.single, 1.25);
      final e = h.eventsNamed('voice_speak').single;
      expect(e['rate'], 1.25);
      expect(e['rate'], backend.synthRates.single,
          reason: '埋点 rate 必须等于实际下发参数');
    });

    test('B5 audition 固定 1.0 也真实下发，不是只写在纯函数里', () async {
      final h = await _Harness.create(realBackend: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.fast);
      await h.voice.speak('Try it', purpose: VoicePurpose.audition);
      expect(backend.speakRates.single, 1.0);
      expect(h.eventsNamed('voice_speak').single['rateSource'], 'fallback');
    });

    test('B6 未注入 ratePolicy 回落 1.0（兼容口径，不是生产装配）', () async {
      final h = await _Harness.create(
          realBackend: false, injectRatePolicy: false);
      final backend = h.backend as _RateBackend;
      await h.setSpeed(TtsSpeed.fast);
      await h.voice.speak('Hello');
      expect(backend.speakRates.single, 1.0);
      // 生产与 E2E 两个入口都必须注入，防止这种回落发生在真实应用里。
      final main = File('lib/main.dart').readAsStringSync();
      final e2e = File('lib/main_e2e.dart').readAsStringSync();
      expect(main.contains('ratePolicy: voiceRatePolicy'), isTrue);
      expect(e2e.contains('ratePolicy: voiceRatePolicy'), isTrue);
      expect(main.contains('globalFactor: () => progress.ttsSpeed.factor'),
          isTrue);
      expect(e2e.contains('globalFactor: () => progress.ttsSpeed.factor'),
          isTrue);
    });
  });

  // ================================================================
  // C Backend 参数应用测试
  // ================================================================
  group('C Backend 参数应用测试 · LegacyVoiceBackend → 引擎裸 rate', () {
    test('C1 speak 三档 → 引擎 rateAtSpeak 实际改变（0.165/0.22/0.275）',
        () async {
      for (final (factor, want) in [
        (0.75, 0.165),
        (1.0, 0.22),
        (1.25, 0.275),
      ]) {
        final h = await _Harness.create();
        final backend = h.backend as LegacyVoiceBackend;
        final ok = await backend.speak(
          'Hello',
          binding: const VoiceBinding(
              engine: 'flutter_tts',
              licenseStatus: VoiceLicenseStatus.confirmed),
          semanticVoiceKey: 'semantic:v1_default',
          rateFactor: factor,
        );
        expect(ok.ok, isTrue);
        expect(h.adapter.rateAtSpeak.single, closeTo(want, 1e-9),
            reason: '倍率 $factor 未真正应用到系统引擎');
        expect(VoiceSpeed.systemForRate(factor), closeTo(want, 1e-9));
      }
    });

    test('C2 speak 播完恢复 profile.rate，不污染用户档位', () async {
      final h = await _Harness.create();
      await h.setSpeed(TtsSpeed.fast); // profile.rate = 0.275
      final backend = h.backend as LegacyVoiceBackend;
      await backend.speak('Hello',
          binding: null,
          semanticVoiceKey: 'semantic:v1_default',
          rateFactor: 0.75);
      expect(h.adapter.rateAtSpeak.single, closeTo(0.165, 1e-9));
      expect(h.adapter.lastRate, closeTo(0.275, 1e-9),
          reason: '统一倍率只是本次播放参数，不能写回用户档位');
    });

    test('C3 speakAndWait(rateFactor) → rateAtAwait = systemForRate', () async {
      final h = await _Harness.create();
      final backend = h.backend as LegacyVoiceBackend;
      for (final (factor, want) in [(0.75, 0.165), (1.25, 0.275)]) {
        final ok = await backend.speakAndWait('Hello',
            binding: null,
            semanticVoiceKey: 'semantic:v1_default',
            rateFactor: factor);
        expect(ok.ok, isTrue);
        expect(h.adapter.rateAtAwait.last, closeTo(want, 1e-9));
      }
      expect(h.adapter.rateAtAwait.length, 2);
    });

    test('C4 synthesizeToFile(rateFactor) → rateAtSynth = systemForRate',
        () async {
      final h = await _Harness.create();
      final backend = h.backend as LegacyVoiceBackend;
      final ok = await backend.synthesizeToFile('Hello', '/tmp/a.wav',
          binding: null,
          semanticVoiceKey: 'semantic:v1_default',
          rateFactor: 1.25);
      expect(ok.ok, isTrue);
      expect(h.adapter.rateAtSynth.single, closeTo(0.275, 1e-9));
    });

    test('C5 piper_vits 分支：rateFactor 经 hdForRate 三档吸附', () async {
      final hd = _RateHdService();
      final adapter = _RateAdapter();
      final tts = TtsService(adapter: adapter);
      await tts.init();
      final backend = LegacyVoiceBackend(tts: tts, hdVoice: hd);
      const binding = VoiceBinding(
          engine: 'piper_vits',
          licenseStatus: VoiceLicenseStatus.confirmed);
      for (final (factor, want) in [
        (0.75, VoiceSpeed.hdSlow),
        (1.0, VoiceSpeed.hdNormal),
        (1.25, VoiceSpeed.hdFast),
      ]) {
        final ok = await backend.speak('Hello',
            binding: binding,
            semanticVoiceKey: 'semantic:v1_default',
            rateFactor: factor);
        expect(ok.ok, isTrue);
        expect(hd.lastSpeed, want);
      }
      expect(adapter.speakCalls, 0, reason: '高清分支不应再叠一层系统引擎发声');
    });

    test('C6 Backend 直接收到非法 rateFactor 时不把非法 rate 喂给引擎', () async {
      for (final bad in [double.nan, double.infinity, 0.0, -1.0, 5.0]) {
        final h = await _Harness.create();
        final backend = h.backend as LegacyVoiceBackend;
        await backend.speak('Hello',
            binding: null,
            semanticVoiceKey: 'semantic:v1_default',
            rateFactor: bad);
        expect(h.adapter.rateAtSpeak.single, closeTo(0.22, 1e-9),
            reason: '非法倍率 $bad 应退化为当前档位（标准档 0.22）');
        expect(h.adapter.rates.every((r) => r.isFinite && r > 0), isTrue);
      }
    });
  });

  // ================================================================
  // D 业务链集成测试
  // ================================================================
  group('D 业务链集成测试 · 设置 → 持久化 → 策略 → UVS → 实际引擎参数', () {
    test('D1 默认 / 慢 / 快三档：设置写入后实际下发参数确实改变', () async {
      final h = await _Harness.create();
      final observed = <double>[];
      for (final s in TtsSpeed.values) {
        h.adapter.rateAtSpeak.clear();
        await h.setSpeed(s);
        final r = await h.voice.speak('Hello');
        expect(r.ok, isTrue, reason: '${s.name} 档仍须正常发声');
        observed.add(h.adapter.rateAtSpeak.single);
      }
      // TtsSpeed.values 顺序为 slow / normal / fast（loaders.dart:683）。
      expect(observed,
          [closeTo(0.165, 1e-9), closeTo(0.22, 1e-9), closeTo(0.275, 1e-9)]);
      expect(observed[0], isNot(observed[1]),
          reason: '用户改档后实际播放参数必须改变');
      expect(observed[0], isNot(observed[2]));
    });

    test('D2 修改语速后重新进入页面：同一实例现读现用，下一句即生效', () async {
      final h = await _Harness.create();
      await h.voice.speak('First');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.22, 1e-9));
      await h.setSpeed(TtsSpeed.slow);
      // 不重建服务，模拟页面重新进入后再次点朗读。
      await h.voice.speak('Second');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.165, 1e-9));
      await h.setSpeed(TtsSpeed.fast);
      await h.voice.speak('Third');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.275, 1e-9));
    });

    test('D3 重启应用：新 ProgressService 从同一 DB 读回档位，引擎参数仍生效',
        () async {
      final dir = await Directory.systemTemp.createTemp('d10_restart_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final path = '${dir.path}/progress.db';
      final first = await _Harness.create(dbPath: path);
      await first.setSpeed(TtsSpeed.fast);
      expect(first.progress.ttsSpeed, TtsSpeed.fast);

      // 模拟冷启动：全新 AppDatabase / ProgressService / UVS / TtsService。
      final restarted = await _Harness.create(dbPath: path);
      expect(restarted.progress.ttsSpeed, TtsSpeed.fast);
      final r = await restarted.voice.speak('Hello');
      expect(r.ok, isTrue);
      expect(restarted.adapter.rateAtSpeak.single, closeTo(0.275, 1e-9),
          reason: '重启后不能回落到标准档');
    });

    test('D4 不同业务域使用相同全局语速时，实际参数一致', () async {
      final h = await _Harness.create();
      await h.setSpeed(TtsSpeed.slow);
      for (final p in [
        VoicePurpose.dynamicSpeech,
        VoicePurpose.listeningPick,
        VoicePurpose.article,
        VoicePurpose.preGenerated,
      ]) {
        h.adapter.rateAtSpeak.clear();
        await h.voice.speak('Hello', purpose: p, levelKey: 'C1');
        expect(h.adapter.rateAtSpeak.single, closeTo(0.165, 1e-9),
            reason: '${p.name} 无内容轴覆盖时必须与全局档一致');
      }
      // audition 是 D10 明确的标准试听例外，单独断言不串档。
      h.adapter.rateAtSpeak.clear();
      await h.voice.speak('Try', purpose: VoicePurpose.audition);
      expect(h.adapter.rateAtSpeak.single, closeTo(0.22, 1e-9));
      expect(h.adapter.lastRate, closeTo(0.165, 1e-9),
          reason: '试听结束后仍恢复用户慢档');
    });

    test('D5 业务级特殊语速符合 D10：A1 override 覆盖全局，B1 回落全局',
        () async {
      final h = await _Harness.create();
      await h.setSpeed(TtsSpeed.slow); // 全局 0.75
      await h.progress.listening.setSpeedOverride('A1', 1.25);
      expect(h.progress.listening.speedOverrideFor('A1'), 1.25);
      expect(h.progress.listening.speedOverrideFor('B1'), isNull);

      await h.voice.speak('A1 article',
          purpose: VoicePurpose.article, levelKey: 'A1');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.275, 1e-9));
      await h.voice.speak('B1 article',
          purpose: VoicePurpose.article, levelKey: 'B1');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.165, 1e-9));
      // 实时降级（F-1 路径）与精确 WAV 的场景轴口径一致。
      await h.voice.speakAndWait('A1 live',
          purpose: VoicePurpose.article, levelKey: 'A1');
      expect(h.adapter.rateAtAwait.single, closeTo(0.275, 1e-9),
          reason: '阶段3前 Backend 忽略 rateFactor，实时降级错用全局档');
    });

    test('D6 切换 V1/V3 音色后语速规则保持一致', () async {
      final h = await _Harness.create();
      await h.setSpeed(TtsSpeed.fast);
      await h.voice.speak('V1');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.275, 1e-9));
      expect(await h.voice.selectVoice('v3_male', requireEligible: true), isTrue);
      expect(h.voice.activeVoiceId, 'v3_male');
      await h.voice.speak('V3');
      expect(h.adapter.rateAtSpeak.last, closeTo(0.275, 1e-9),
          reason: '语速与音色解耦，切音色不得改变任何倍率来源');
      expect(h.eventsNamed('voice_speak').last['rate'], 1.25);
      expect(h.eventsNamed('voice_speak').last['semanticKey'],
          'semantic:v3_male');
      expect(h.voice.resolveRate(VoicePurpose.dynamicSpeech).rate, 1.25);
    });

    test('D7 旧配置迁移兼容：脏 key 回落、两 kv key 均保留不互相覆盖', () async {
      final dir = await Directory.systemTemp.createTemp('d10_dirty_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final db = AppDatabase(path: '${dir.path}/progress.db');
      await ProgressService(db: db).init();

      // 直接写脏持久化值（模拟旧版本 / 手工改库），再冷启动读回。
      await db.setKv('ttsSpeed', 'slower');
      await db.setKv('listen_speed_overrides', '{bad json');
      final p = ProgressService(db: db);
      await p.init();
      expect(p.ttsSpeed, TtsSpeed.normal);
      expect(p.listening.speedOverrideFor('A1'), isNull);

      // 两个 key 各自独立，写全局不擦内容轴，写内容轴不改全局档。
      await p.setTtsSpeed(TtsSpeed.fast);
      await p.listening.setSpeedOverride('A1', 0.75);
      expect(p.ttsSpeed, TtsSpeed.fast);
      expect(p.listening.speedOverrideFor('A1'), 0.75);
      final store = File('lib/services/listening_store.dart').readAsStringSync();
      final loaders = File('lib/services/loaders.dart').readAsStringSync();
      expect(
          store.contains(
              "static const kSpeedOverrides = 'listen_speed_overrides'"),
          isTrue);
      expect(loaders.contains("_put('ttsSpeed', s.name)"), isTrue);
      expect(loaders.contains("TtsSpeed.fromKey(_kv('ttsSpeed'))"), isTrue);
    });

    test('D8 非法 / 越界语速值在真实链路上被归一化', () async {
      final h = await _Harness.create();
      // 直接把非法倍率塞进策略（模拟持久化脏数据），验证 UVS 不制造静音。
      final svc = UnifiedVoiceService(
        settings: h.settings,
        catalog: h.catalog,
        offlinePackReady: () => true,
        backend: h.backend,
        ratePolicy: VoiceRatePolicy(
          globalFactor: () => double.nan,
          scenarioFactor: (_) => 9.0,
        ),
      );
      final r = await svc.speak('Hello', purpose: VoicePurpose.article);
      expect(r.ok, isTrue);
      expect(h.adapter.rateAtSpeak.single, closeTo(0.22, 1e-9),
          reason: '双轴都非法时回落标准档 1.0 → 引擎 0.22');
    });

    test('D9 端到端：Backend 确实接收并应用归一化后的参数', () async {
      final h = await _Harness.create();
      final backend = h.backend as LegacyVoiceBackend;
      await h.setSpeed(TtsSpeed.slow);
      final intent = h.voice.resolveRate(VoicePurpose.dynamicSpeech);
      expect(intent.rate, 0.75);
      // 用 UVS 解析出的同一个值驱动 Backend，证明「计算结果 = 播放参数」。
      await backend.speak('Hello',
          binding: null,
          semanticVoiceKey: 'semantic:v1_default',
          rateFactor: intent.rate);
      expect(h.adapter.rateAtSpeak.single,
          closeTo(VoiceSpeed.systemForRate(intent.rate!), 1e-9));
      // 再走一次完整链，核对埋点参数与引擎参数同源。
      await h.voice.speak('Again');
      final e = h.eventsNamed('voice_speak');
      expect(e.single['rate'], 0.75);
      expect(h.adapter.rateAtSpeak.last, closeTo(0.165, 1e-9));
    });
  });

  // ================================================================
  // E 保护与生命周期
  // ================================================================
  group('E 保护与生命周期 · 精确 WAV / 闸门 / 暂停恢复停止退出', () {
    test('E1 精确 WAV 播放语义未被破坏', () {
      final player = File('lib/services/listening_player.dart').readAsStringSync();
      final audio = File('lib/services/listening_audio.dart').readAsStringSync();
      expect(player.contains('播放端固定 1.0，变速全部在合成侧完成'), isTrue);
      expect(player.contains('setSpeed('), isFalse,
          reason: '精确 WAV 不得在播放端叠加变速');
      expect(audio.contains("String _keyFor(String base, double rate)"), isTrue,
          reason: '缓存键必须带档位');
      expect(audio.contains("'\$base@\${rate.toStringAsFixed(2)}'"), isTrue);
      expect(audio.contains('Future<bool> synthesizeToFile(String text, String fullPath,'),
          isTrue);
      // UVS 的 synthesizeToFile 仍无生产调用点（沿用阶段2边界测试口径）。
      const productionDirs = ['lib/steps/', 'lib/screens/', 'lib/ui/'];
      final hits = <String>[];
      for (final dir in productionDirs) {
        for (final entity in Directory(dir).listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          if (entity.readAsStringSync().contains('.synthesizeToFile(')) {
            hits.add(entity.path);
          }
        }
      }
      expect(hits, isEmpty,
          reason: '精确 WAV 不得被误迁为动态 TTS 统一入口：$hits');
    });

    test('E2 授权 pending / 资源不可用 / 校验失败仍遵循原有闸门', () async {
      // pending 授权：算好了倍率也不允许进 Backend。
      final pending = await _Harness.create(
          realBackend: false, catalogRaw: () => _catalogRaw(license: 'pending'));
      await pending.setSpeed(TtsSpeed.fast);
      final pr = await pending.voice.speak('Hello');
      expect(pr.errorCode, UnifiedVoiceErrorCode.pendingLicense);
      expect((pending.backend as _RateBackend).speakRates, isEmpty);
      expect(pending.eventsNamed('voice_speak_blocked').single['reason'],
          'pendingLicense');

      // 资源未下载。
      final noRes = await _Harness.create(
          realBackend: false, offlinePackReady: false);
      final nr = await noRes.voice.speak('Hello');
      expect(nr.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(nr.message, contains('下载'));
      expect((noRes.backend as _RateBackend).speakRates, isEmpty);

      // 完整性校验失败：仍拒绝，且提示与「未下载」区分。
      final failed = await _Harness.create(
          realBackend: false, resourceFailed: () => true);
      final fr = await failed.voice.speak('Hello');
      expect(fr.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(fr.message, contains('校验失败'));
      expect((failed.backend as _RateBackend).speakRates, isEmpty);
    });

    test('E3 暂停 / 恢复 / 停止 / 退出页面不受语速归一影响', () async {
      final h = await _LiveHarness.create();
      addTearDown(() => h.controller.dispose());
      await h.progress.listening.setSpeedOverride('A1', 1.25);
      final gate = Completer<UnifiedVoiceResult>();
      h.backend.gate = gate;

      final playing = h.controller.togglePlay();
      await h.backend.firstCallStarted.future;
      expect(h.controller.livePlaying, isTrue);
      expect(h.backend.waitRates.single, 1.25,
          reason: '主循环下发的倍率必须是内容轴');

      await h.controller.pause();
      expect(h.controller.livePlaying, isFalse);
      expect(h.backend.stopCalls, greaterThanOrEqualTo(1));
      gate.complete(const UnifiedVoiceResult(ok: true));
      await playing;
      expect(h.backend.waitRates.length, 1, reason: '暂停后不得继续下一句');

      await h.controller.togglePlay();
      expect(h.controller.completed, isTrue);
      expect(h.backend.waitRates, [1.25, 1.25, 1.25],
          reason: '恢复后每句仍使用同一内容轴倍率');
      expect(h.backend.stopCalls, greaterThanOrEqualTo(1));
    });

    test('E4 阶段2成果保护：静默换声显式打标、统一入口不下放旧逻辑', () {
      final loaders = File('lib/services/loaders.dart').readAsStringSync();
      final hd = File('lib/services/hd_voice.dart').readAsStringSync();
      expect(loaders.contains("'userVoiceOverridden': true"), isTrue);
      expect(loaders.contains('bool get lastVoiceOverridden => _hdFellBack;'),
          isTrue);
      expect(hd.contains("'userVoiceOverridden': true"), isTrue);
      // 统一入口仍是唯一设置入口，未因语速改造新增第二套配置。
      final uvs = File('lib/services/voice/unified_voice_service.dart')
          .readAsStringSync();
      expect(uvs.contains('rateFactor: intent.rate'), isTrue);
      expect(uvs.contains("'rate': intent.rate"), isTrue);
    });
  });
}
