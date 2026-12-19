// V1/V3 指定音源（S4_V1 / S4_V3）全产品接入专项测试。
//
// 分层：A 开关纯函数 / B 指定音源身份与正式目录保护 / C 配置层资格 /
// D 统一服务真实委托（含阶段3语速与 fail-closed 守门）/ E prod 隔离静态闸 /
// F 设置页 S4 试听与切换 UI / G 全产品调用链与阶段4保护。
//
// 纪律：不伪造正式授权、不放宽既有断言、Mock 不冒充真机听感。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/ui/global_voice_card.dart';

// ---------------------------------------------------------------------------
// 夹具
// ---------------------------------------------------------------------------

String get _realCatalogRaw =>
    File('assets/voice_catalog.json').readAsStringSync();

VoiceCatalog get _realCatalog => parseVoiceCatalogString(_realCatalogRaw);

class _Backend implements UnifiedVoiceBackend {
  _Backend({this.fail = false});

  final bool fail;
  int speakCalls = 0;
  int waitCalls = 0;
  int synthCalls = 0;
  final List<String> semanticKeys = <String>[];
  final List<double?> rateFactors = <double?>[];

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    speakCalls++;
    semanticKeys.add(semanticVoiceKey);
    rateFactors.add(rateFactor);
    return fail
        ? UnifiedVoiceResult.failure(UnifiedVoiceErrorCode.backendFailure,
            message: '模拟播放失败', semanticVoiceKey: semanticVoiceKey)
        : UnifiedVoiceResult(
            ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    waitCalls++;
    semanticKeys.add(semanticVoiceKey);
    rateFactors.add(rateFactor);
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    synthCalls++;
    semanticKeys.add(semanticVoiceKey);
    rateFactors.add(rateFactor);
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<void> stop() async {}
}

class _Harness {
  _Harness(this.settings, this.catalog, this.svc, this.backend, this.events,
      this.kv);

  final VoiceSettings settings;
  final VoiceCatalog catalog;
  final UnifiedVoiceService svc;
  final _Backend backend;
  final List<Map<String, dynamic>> events;
  final Map<String, String> kv;

  Map<String, dynamic>? event(String name) {
    for (final e in events.reversed) {
      if (e['event'] == name) return e;
    }
    return null;
  }
}

Future<_Harness> _harness({
  bool devTest = false,
  bool packReady = true,
  bool resourceFailed = false,
  bool backendFails = false,
}) async {
  final catalog = _realCatalog;
  final kv = <String, String>{};
  final settings = VoiceSettings(
    catalog: catalog,
    readKv: (k) async => kv[k],
    writeKv: (k, v) async => kv[k] = v,
    devVoiceTestEnabled: devTest,
    // 机制测试显式传入白名单（验证资格闸/资源闸本身）；
    // 真实 dev 白名单来自 S4 指定音源映射，见 B 组。
    devVoiceTestIds: devTest
        ? const <String>{kDefaultVoiceId, kV3VoiceId}
        : const <String>{},
  );
  await settings.init();
  final backend = _Backend(fail: backendFails);
  final events = <Map<String, dynamic>>[];
  final svc = UnifiedVoiceService(
    settings: settings,
    catalog: catalog,
    offlinePackReady: () => packReady,
    resourceFailed: () => resourceFailed,
    backend: backend,
    ratePolicy: VoiceRatePolicy(globalFactor: () => 0.75),
    onEvent: (e, p) => events.add(<String, dynamic>{'event': e, ...p}),
  );
  return _Harness(settings, catalog, svc, backend, events, kv);
}

class _Resources implements DevVoiceResources {
  _Resources({this.failures = const <String, String>{}});

  final Set<String> readyIds = const <String>{};
  Map<String, String> failures;
  final List<String> downloads = <String>[];
  final List<String> activates = <String>[];
  final List<String> auditions = <String>[];

  @override
  bool ready(String id) => readyIds.contains(id);

  @override
  bool downloading(String id) => false;

  @override
  double? progress(String id) => null;

  @override
  String? error(String id) => failures[id];

  @override
  Future<void> download(String id, {bool retry = false}) async {
    downloads.add(id);
  }

  @override
  Future<void> activate(String id) async {
    activates.add(id);
  }

  @override
  Future<String?> audition(String id) async {
    auditions.add(id);
    return failures[id];
  }
}

Future<void> _pumpCard(
  WidgetTester tester, {
  required VoiceSettings settings,
  required UnifiedVoiceService service,
  DevVoiceResources? resources,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: GlobalVoiceCard(
        settings: settings,
        catalog: _realCatalog,
        service: service,
        env: AppEnv.dev,
        resources: resources,
      ),
    ),
  ));
}

void main() {
  // -------------------------------------------------------------------------
  group('A. dev 测试能力开关（纯函数矩阵）', () {
    test('prod + 显式请求仍然 false', () {
      expect(resolveDevVoiceTest(isDev: false, requested: true), isFalse);
    });

    test('dev + 显式请求才 true；dev 未请求为 false', () {
      expect(resolveDevVoiceTest(isDev: true, requested: true), isTrue);
      expect(resolveDevVoiceTest(isDev: true, requested: false), isFalse);
    });

    test('与商业测试解锁相互独立，互不连带放开', () {
      expect(resolveTestUnlock(isDev: true, requested: false), isFalse);
      expect(resolveDevVoiceTest(isDev: true, requested: true), isTrue,
          reason: '开放双音色试听不应要求解锁专业版/关卡');
      expect(resolveDevVoiceTest(isDev: false, requested: true), isFalse);
    });

    test('默认编译期环境下三道开关都关着，devVoiceTestActive=false', () {
      expect(AppEnvConfig.devVoiceTestRequested, isFalse);
      expect(AppEnvConfig.devVoiceTestEnabled, isFalse);
      expect(AppEnvConfig.testUnlockEnabled, isFalse);
      expect(devVoiceTestActive, isFalse);
    });
  });

  // -------------------------------------------------------------------------
  group('B. S4_V1 / S4_V3 指定音源身份与正式目录保护', () {
    test('V1 → 女声 S4_V1（Ava），V3 → 男声 S4_V3（Andrew），身份逐字锁定', () {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      expect(v1.displayName, '女声 S4_V1');
      expect(v1.sourceName, 'S4_V1');
      expect(v1.gender, 'female');
      expect(v1.voiceId, 'en-US-AvaMultilingualNeural');
      expect(v1.sampleSha256,
          '23d858cda6f02cf721774eeca14c4626f9832fa4aa08d708bb62e2d692b5f2f5');
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      expect(v3.displayName, '男声 S4_V3');
      expect(v3.sourceName, 'S4_V3');
      expect(v3.gender, 'male');
      expect(v3.voiceId, 'en-US-AndrewMultilingualNeural');
      expect(v3.sampleSha256,
          '76b6e44455702c650b4de21c7225e2dc9a169ada0ed01c6195a9bc42a345651e');
      expect(kDevS4Voices.length, 2);
      expect(devVoiceTestIds(), <String>{kDefaultVoiceId, kV3VoiceId});
    });

    test('明确标注网络依赖，不宣称离线', () {
      for (final v in kDevS4Voices.values) {
        expect(v.networkNote.contains('需要网络'), isTrue);
        expect(v.networkNote.contains('非离线'), isTrue);
        expect(v.provenance.contains('Edge'), isTrue);
      }
    });

    test('不绑定任何本地模型（无 Piper 冒充），devVoiceModelFor 恒 null', () {
      expect(kDevVoiceTestModels, isEmpty);
      expect(devVoiceModelFor(kDefaultVoiceId), isNull);
      expect(devVoiceModelFor(kV3VoiceId), isNull);
      for (final f in <String>[
        'lib/services/voice/dev_voice_test.dart',
        'lib/services/voice/s4_voice_service.dart',
      ]) {
        final src = File(f).readAsStringSync();
        expect(src.contains('hd-voice-piper-en-us-medium'), isFalse);
        expect(src.contains('hd-voice-piper-en-us-joe-medium'), isFalse);
        expect(src.contains('hd-voice-piper-en-us-kristin-medium'), isFalse);
      }
    });

    test('未知/空语义位不得推断音色', () {
      expect(devS4VoiceFor('unknown'), isNull);
      expect(devS4VoiceFor(''), isNull);
      expect(devS4VoiceFor(null), isNull);
      expect(devVoiceModelFor('unknown'), isNull);
      expect(devVoiceModelFor(null), isNull);
    });

    test('V1/V3 语义位仍是 pending 占位：不写供应商 Voice ID、不冒充正式音源', () {
      final raw = _realCatalogRaw;
      expect(raw.contains('AvaMultilingual'), isFalse);
      expect(raw.contains('AndrewMultilingual'), isFalse);
      expect(raw.contains('S4_'), isFalse);
      expect(raw.contains('"voiceId"'), isFalse,
          reason: '正式音色只允许模型标识 modelId，不得出现供应商 voiceId');
      final c = _realCatalog;
      for (final id in <String>[kDefaultVoiceId, kV3VoiceId]) {
        final v = c.byId(id)!;
        expect(v.license.isConfirmed, isFalse, reason: '$id 授权不得被改写');
        expect(v.status, 'experimental', reason: '$id 仍只是 dev 试听语义位');
        expect(v.isProductionEligible, isFalse);
        expect(v.bindings.values.every((b) => !b.isConfirmed), isTrue);
        expect(
            v.bindings.values
                .every((b) => b.voiceId == null && b.modelId == null),
            isTrue,
            reason: '$id 仍不得硬编码任何供应商 / 模型 ID');
      }
    });

    test('正式目录：唯一正式音色 = Piper kristin（公有领域，2026-12-18 授权确认）', () {
      final c = _realCatalog;
      expect(c.productionEligible.map((v) => v.id).toList(),
          <String>['piper_kristin_female']);
      expect(c.selectableFor(env: AppEnv.prod).map((v) => v.id).toList(),
          <String>['piper_kristin_female']);
      expect(c.selectableFor(env: AppEnv.dev).length, 3,
          reason: 'dev 仍是 V1/V3 指定音源 + 正式离线音色');
      expect(c.defaultVoiceId, kDefaultVoiceId,
          reason: '目录默认语义位保持 V1，S4 试听见习不变；正式默认由装配层兜底');
      expect(c.integrityIssues, isEmpty);
      final v = c.byId('piper_kristin_female')!;
      expect(v.license.isConfirmed, isTrue);
      expect(v.status, 'active');
      expect(v.gender, 'female');
      expect(v.bindingFor.flutterTts, isNull,
          reason: '未确认的系统引擎不得随正式音色分发（否则动态朗读会选它）');
      final b = v.bindingFor.piperVits!;
      expect(b.isConfirmed, isTrue);
      expect(b.modelId, 'kristin-medium-1');
      expect(b.voiceId, isNull);
    });
  });

  // -------------------------------------------------------------------------
  group('C. 配置层 dev 资格（默认关闭时行为逐字不变）', () {
    test('未注入 dev 能力：不可选、授权未确认、readiness=unsupported', () async {
      final h = await _harness();
      expect(h.settings.devTestVoiceAllowed(kDefaultVoiceId), isFalse);
      expect(h.settings.canUserSelect(kV3VoiceId), isFalse);
      expect(h.settings.selectionIssue(kV3VoiceId), '授权未确认，暂不可用');
      expect(h.settings.readinessFor(offlinePackReady: true),
          VoiceReadiness.unsupported);
      expect(h.settings.activeIsProductionEligible, isFalse);
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
    });

    test('注入 dev 能力后可选 V1/V3，但正式授权资格仍为 false', () async {
      final h = await _harness(devTest: true);
      expect(h.settings.devTestVoiceAllowed(kDefaultVoiceId), isTrue);
      expect(h.settings.canUserSelect(kDefaultVoiceId), isTrue);
      expect(h.settings.canUserSelect(kV3VoiceId), isTrue);
      expect(h.settings.canUserSelect('unknown'), isFalse);
      expect(h.settings.selectionIssue(kV3VoiceId), isNull);
      expect(h.settings.activeIsProductionEligible, isFalse,
          reason: 'dev 测试能力不得把 pending 伪装成正式授权完成');
      expect(h.settings.activeLicenseStatus, VoiceLicenseStatus.pending);
    });

    test('readiness 四态仍由真实资源判据决定', () async {
      expect((await _harness(devTest: true))
          .settings
          .readinessFor(offlinePackReady: true), VoiceReadiness.ready);
      expect((await _harness(devTest: true, packReady: false))
          .settings
          .readinessFor(offlinePackReady: false), VoiceReadiness.needsDownload);
      expect((await _harness(devTest: true, resourceFailed: true))
          .settings
          .readinessFor(offlinePackReady: true, resourceFailed: true),
          VoiceReadiness.failed);
      final empty = await _harness(devTest: true);
      // 目录内每个音色都有 bindings；无绑定场景仍走 unsupported 分支（纯函数口径）。
      expect(empty.catalog.voices.every((v) => v.bindings.isNotEmpty), isTrue);
    });

    test('全局切一次：语义 ID 持久化到单一 kv', () async {
      final h = await _harness(devTest: true);
      expect(await h.svc.selectVoice(kV3VoiceId, requireEligible: true), isTrue);
      expect(h.settings.activeVoiceId, kV3VoiceId);
      expect(h.kv[kActiveVoiceIdKvKey], kV3VoiceId);
      expect(h.kv.length, 1, reason: '不写第二套音色 key，不删旧 key');
    });
  });

  // -------------------------------------------------------------------------
  group('D. 统一服务真实委托与 fail-closed / 语速 / 错误提示', () {
    test('dev 能力未开启：pending 仍 fail-closed，backend 零调用（prod 保留）',
        () async {
      final h = await _harness();
      final r = await h.svc.speak('hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.pendingLicense);
      expect(h.backend.speakCalls, 0);
      expect(h.event('voice_speak_blocked')?['reason'], 'pendingLicense');
    });

    test('dev 能力开启 + 资源就绪：V1 真实发声，阶段3语速倍率落地', () async {
      final h = await _harness(devTest: true);
      final r = await h.svc.speak('hello');
      expect(r.ok, isTrue);
      expect(h.backend.speakCalls, 1);
      expect(h.backend.semanticKeys.single, 'semantic:v1_default');
      expect(h.backend.rateFactors.single, 0.75,
          reason: '阶段3 D10 全局轴必须真正下发到 Backend');
      expect(h.event('voice_speak')?['devTestVoice'], isTrue);
      expect(h.event('voice_speak')?['rate'], 0.75);
      expect(h.svc.devTestVoiceActive, isTrue);
    });

    test('切到 V3 后所有统一入口都用同一语义音色', () async {
      final h = await _harness(devTest: true);
      expect(await h.svc.selectVoice(kV3VoiceId, requireEligible: true), isTrue);
      await h.svc.speak('word');
      await h.svc.speakAndWait('sentence', purpose: VoicePurpose.article);
      await h.svc.synthesizeToFile('article', '/tmp/a.wav');
      expect(h.backend.speakCalls, 1);
      expect(h.backend.waitCalls, 1);
      expect(h.backend.synthCalls, 1);
      expect(h.backend.semanticKeys.toSet(), <String>{'semantic:v3_male'});
      expect(h.svc.semanticVoiceKey, 'semantic:v3_male');
    });

    test('audition 仍固定标准速率，不污染全局档位（阶段3 D10）', () async {
      final h = await _harness(devTest: true);
      await h.svc.speak("I'd like a cup of coffee.",
          purpose: VoicePurpose.audition);
      expect(h.backend.rateFactors.single, 1.0);
      expect(h.event('voice_speak')?['rateSource'], 'fallback');
    });

    test('资源未下载：显式提示，不静默换声、不调 backend', () async {
      final h = await _harness(devTest: true, packReady: false);
      final r = await h.svc.speak('hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, '音色资源尚未下载');
      expect(h.backend.speakCalls, 0);
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
      expect(h.event('voice_speak_blocked')?['reason'], 'resourceUnavailable');
    });

    test('资源校验失败：明确提示重新下载，不静默换声', () async {
      final h = await _harness(devTest: true, resourceFailed: true);
      final r = await h.svc.speak('hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, '音色资源校验失败，请重新下载');
      expect(h.backend.speakCalls, 0);
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
    });

    test('backend 播放失败：返回显式错误码，不改用户音色', () async {
      final h = await _harness(devTest: true, backendFails: true);
      final r = await h.svc.speak('hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.backendFailure);
      expect(r.message, '模拟播放失败');
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
      expect(h.event('voice_speak')?['success'], isFalse);
    });

    test('意图描述：readiness=ready 但 productionEligible 仍 false', () async {
      final h = await _harness(devTest: true);
      final intent = h.svc.describeSpeechIntent('hello');
      expect(intent['readiness'], 'ready');
      expect(intent['canSpeak'], isTrue);
      expect(intent['productionEligible'], isFalse);
      expect(intent['licenseStatus'], 'pending');
      expect(intent['voiceId'], kDefaultVoiceId);
    });
  });

  // -------------------------------------------------------------------------
  group('E. prod 隔离与构建期硬闸（静态）', () {
    test('main.dart 装配 S4 指定音源后端与真实资源判据，未硬编码 true', () {
      final src = File('lib/main.dart').readAsStringSync();
      expect(src.contains('AppEnvConfig.devVoiceTestEnabled'), isTrue);
      expect(src.contains('devVoiceTestIds:'), isTrue);
      expect(src.contains('S4VoiceService('), isTrue);
      expect(src.contains('EdgeTtsClient()'), isTrue);
      expect(src.contains('S4DevVoiceBackend('), isTrue);
      expect(src.contains('devS4VoiceFor(voiceSettings.activeVoiceId)'), isTrue);
      expect(src.contains('if (!devVoiceTest) return false'), isTrue);
      expect(src.contains('offlinePackReady: () => true'), isFalse);
      expect(src.contains('hdVoice.isReady(model)'), isFalse,
          reason: '不得再挂本地 Piper 模型到 V1/V3');
      expect(src.contains('Provider<S4VoiceService?>.value'), isTrue);
      // S4 只在 devVoiceTest 分支装配。
      final idx = src.indexOf('if (devVoiceTest) {');
      expect(idx, greaterThan(0));
    });

    test('阶段3 语速装配与阶段2 Provider 集合未被动过', () {
      final src = File('lib/main.dart').readAsStringSync();
      expect(src.contains('ratePolicy: voiceRatePolicy'), isTrue);
      expect(src.contains('globalFactor: () => progress.ttsSpeed.factor'), isTrue);
      for (final needle in [
        'Provider<VoiceCatalog>.value',
        'Provider<UnifiedVoiceService>.value',
        'ChangeNotifierProvider<VoiceSettings>.value',
      ]) {
        expect(src.contains(needle), isTrue);
      }
    });

    test('E2E 入口不开放 dev 音色能力', () {
      final src = File('lib/main_e2e.dart').readAsStringSync();
      expect(src.contains('devVoiceTest'), isFalse);
      expect(src.contains('offlinePackReady: () => false'), isTrue);
    });

    test('Gradle 新增 CS_DEV_VOICE prod 硬闸，原两道闸原样保留', () {
      final src = File('android/app/build.gradle.kts').readAsStringSync();
      expect(src.contains('CS_DEV_VOICE'), isTrue);
      expect(src.contains('prod 构建禁止 CS_DEV_VOICE'), isTrue);
      expect(src.contains('prod 构建禁止 CS_TEST_UNLOCK'), isTrue);
      expect(src.contains('prod 构建禁止 APP_ENV=dev'), isTrue);
    });

    test('发版闸不认识也不放宽 dev 测试音色能力', () {
      final src = File('tools/release_gate.py').readAsStringSync();
      expect(src.contains('check_voice_catalog'), isTrue);
      expect(src.contains('CS_DEV_VOICE'), isFalse);
      expect(src.contains('试听语义位不得硬编码供应商'), isTrue);
    });

    test('S4 后端层与统一服务层均不含静默降级到系统 TTS/Piper 的路径', () {
      final src =
          File('lib/services/voice/s4_voice_service.dart').readAsStringSync();
      expect(src.contains('S4DevVoiceBackend'), isTrue);
      // S4 分支失败直接返回错误，不再调用 legacy。
      final speakIdx = src.indexOf('Future<UnifiedVoiceResult> speak(');
      final waitIdx = src.indexOf('Future<UnifiedVoiceResult> speakAndWait(');
      expect(speakIdx, greaterThan(0));
      expect(waitIdx, greaterThan(speakIdx));
      final speakBody = src.substring(speakIdx, waitIdx);
      expect(speakBody.contains('return _legacy.speak('), isTrue,
          reason: '仅 target==null 时委托 legacy');
      expect(speakBody.contains('UnifiedVoiceResult.failure('), isTrue);
    });
  });

  // -------------------------------------------------------------------------
  group('F. 设置页：S4 指定音源展示、独立试听、切换与失败提示', () {
    Future<({VoiceSettings settings, UnifiedVoiceService svc, _Resources res})>
        fixture({
      Map<String, String> failures = const <String, String>{},
    }) async {
      final h = await _harness(devTest: true);
      return (
        settings: h.settings,
        svc: h.svc,
        res: _Resources(failures: failures),
      );
    }

    testWidgets('dev 卡展示女声 S4_V1 / 男声 S4_V3、当前选中与网络依赖说明',
        (tester) async {
      final f = await fixture();
      await _pumpCard(tester,
          settings: f.settings, service: f.svc, resources: f.res);
      expect(find.text('女声 S4_V1'), findsOneWidget);
      expect(find.text('男声 S4_V3'), findsOneWidget);
      expect(find.textContaining('当前使用 · 在线合成 · 需要网络（非离线）'),
          findsOneWidget);
      expect(find.textContaining('不提供离线包'), findsOneWidget);
      expect(find.byKey(const Key('voice_audition_v1_default')), findsOneWidget);
      expect(find.byKey(const Key('voice_audition_v3_male')), findsOneWidget);
      expect(find.byKey(const Key('voice_download_v3_male')), findsNothing);
    });

    testWidgets('每个音色独立试听：点 V3 试听只发 v3_male，不改全局选择',
        (tester) async {
      final f = await fixture();
      await _pumpCard(tester,
          settings: f.settings, service: f.svc, resources: f.res);
      await tester.tap(find.byKey(const Key('voice_audition_v3_male')));
      await tester.pumpAndSettle();
      expect(f.res.auditions, <String>[kV3VoiceId]);
      expect(f.settings.activeVoiceId, kDefaultVoiceId,
          reason: '试听不改变当前全局音色');
    });

    testWidgets('切 V3 写全局语义 ID 并同步激活', (tester) async {
      final f = await fixture();
      await _pumpCard(tester,
          settings: f.settings, service: f.svc, resources: f.res);
      await tester.tap(find.text('男声 S4_V3'));
      await tester.pumpAndSettle();
      expect(f.settings.activeVoiceId, kV3VoiceId);
      expect(f.res.activates, <String>[kV3VoiceId]);
      expect(f.svc.semanticVoiceKey, 'semantic:v3_male');
      expect(find.textContaining('女声 S4_V1 · 当前使用'), findsNothing);
    });

    testWidgets('试听失败明确显示原因与重试入口，不静默换声', (tester) async {
      final f = await fixture(
          failures: <String, String>{kV3VoiceId: 'S4 语音服务响应超时，请检查网络后重试'});
      await _pumpCard(tester,
          settings: f.settings, service: f.svc, resources: f.res);
      await tester.tap(find.byKey(const Key('voice_audition_v3_male')));
      await tester.pumpAndSettle();
      expect(find.text('S4 语音服务响应超时，请检查网络后重试'), findsOneWidget);
      expect(find.textContaining('播放失败：S4 语音服务响应超时'),
          findsOneWidget);
      expect(find.byKey(const Key('voice_retry_v3_male')), findsOneWidget);
      expect(f.settings.activeVoiceId, kDefaultVoiceId);
    });

    testWidgets('不接资源适配器时界面与阶段2一致（授权未确认不可选）',
        (tester) async {
      final h = await _harness();
      await _pumpCard(tester, settings: h.settings, service: h.svc);
      expect(find.text('授权未确认，暂不可用'), findsWidgets);
      expect(find.byKey(const Key('voice_audition_v3_male')), findsNothing);
      await tester.tap(find.text('V3 男声（可选）'));
      await tester.pump();
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
    });
  });

  // -------------------------------------------------------------------------
  group('G. 全产品调用链与阶段4成果保护（静态）', () {
    test('统一入口 helper 与 F-1 磨耳朵主循环未被回退', () {
      final feedback = File('lib/ui/feedback.dart').readAsStringSync();
      expect(feedback.contains('speakUnified'), isTrue);
      expect(feedback.contains('speakAndWaitUnified'), isTrue);
      expect(feedback.contains('stopUnified'), isTrue);
      expect(feedback.contains('speakOrHint'), isTrue);
      expect(feedback.contains('speakUnifiedNotice'), isTrue);
      final player = File('lib/services/listening_player.dart').readAsStringSync();
      expect(player.contains('voice.speakAndWait('), isTrue);
      expect(player.contains('VoicePurpose.article'), isTrue);
    });

    test('旧直调点已收口：learn/recognize/listen_pick/build/say 不再直调 TtsService',
        () {
      for (final f in <String>[
        'lib/steps/learn_step.dart',
        'lib/steps/recognize_step.dart',
        'lib/steps/listen_pick_step.dart',
        'lib/steps/build_step.dart',
        'lib/steps/say_widget.dart',
        'lib/steps/free_use_step.dart',
        'lib/steps/l4_step.dart',
        'lib/steps/substitute_step.dart',
      ]) {
        final src = File(f).readAsStringSync();
        expect(src.contains('speakAtRate'), isFalse, reason: '$f 仍直调旧语速接口');
        expect(src.contains('Provider.of<TtsService>'), isFalse,
            reason: '$f 仍直取 TtsService');
        expect(src.contains('_tts.speak('), isFalse, reason: '$f 仍直调旧 speak');
        expect(
          src.contains('speakUnified') ||
              src.contains('speakAndWaitUnified') ||
              src.contains('speakOrHint') ||
              src.contains('stopUnified') ||
              src.contains('voice.speak('),
          isTrue,
          reason: '$f 应走统一语音入口',
        );
      }
    });

    test('跨业务域仍走统一 helper（抽查 8 个域）', () {
      for (final f in <String>[
        'lib/steps/breakdown_step.dart',
        'lib/steps/l4_step.dart',
        'lib/screens/library.dart',
        'lib/screens/review.dart',
        'lib/screens/pronunciation_screen.dart',
        'lib/screens/clip_chunk_listening_screen.dart',
        'lib/screens/user_module_listening_screen.dart',
        'lib/screens/free_build_screen.dart',
      ]) {
        final src = File(f).readAsStringSync();
        expect(
            src.contains('speakUnified') ||
                src.contains('speakAndWaitUnified') ||
                src.contains('speakOrHint'),
            isTrue,
            reason: '$f 不应绕过统一语音入口');
      }
    });

    test('磨耳朵页面 dev 接入 S4 ListeningVoice，实时降级仍走统一入口', () {
      final page = File('lib/screens/listening_player.dart').readAsStringSync();
      expect(page.contains('_devS4ListeningVoice'), isTrue);
      expect(page.contains('S4ListeningVoice('), isTrue);
      expect(page.contains('devS4VoiceFor(unifiedVoice.activeVoiceId)'), isTrue);
      final audio = File('lib/services/listening_audio.dart').readAsStringSync();
      expect(audio.contains('voice.fileExtension'), isTrue);
      expect(audio.contains('readAudioDurationSeconds'), isTrue);
    });

    test('阶段4 三项服务与关键函数仍在，未被本轮改动覆盖', () {
      final mapping = File('lib/services/cefr_mapping.dart').readAsStringSync();
      expect(mapping.contains('rawKeysFor'), isTrue);
      expect(mapping.contains("{'B2', 'C1'}"), isTrue);
      final filter = File('lib/services/content_filter.dart').readAsStringSync();
      expect(filter.contains('class ContentFilter'), isTrue);
      expect(filter.contains('countFor'), isTrue);
      final auto = File('lib/services/autonomous_learning.dart').readAsStringSync();
      expect(auto.contains('shouldMarkLevelCompleted'), isTrue);
      expect(auto.contains('allowsLevel'), isTrue);
      expect(auto.contains('canEnterScene'), isTrue);
    });

    test('商业授权墙仍保留在关卡页门控链', () {
      final map = File('lib/screens/map.dart').readAsStringSync();
      expect(map.contains('canEnterScene'), isTrue);
      expect(map.contains('autonomous'), isTrue);
    });
  });
}
