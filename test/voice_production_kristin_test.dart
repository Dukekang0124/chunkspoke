// 正式音源接入（2026-12-18）：Piper en_US-kristin-medium（LibriVox 公有领域）作为
// 唯一「授权已确认」的正式离线音色。
//
// 覆盖：目录/绑定契约 → 装配层正式默认兜底 → 统一服务 fail-closed 与就绪 →
// 发音包身份锁（modelId 对齐）→ 顺序朗读走离线引擎 ≠ 系统 TTS → 生产卡片下载/试听。
//
// 纪律：不改任何既有断言，本文件只做新增覆盖；假实现只替代最底层引擎，
// 目录、配置层、统一服务、后端适配器全部用真实类。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/hd_voice.dart';
import 'package:chunkspoke_flutter/services/hd_voice_types.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_pack_resources.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/services/vosk_model.dart';
import 'package:chunkspoke_flutter/ui/global_voice_card.dart';

const String kKristinVoiceId = 'piper_kristin_female';
const String kKristinPackId = 'hd-voice-piper-en-us-kristin-medium';
const String kLjspeechPackId = 'hd-voice-piper-en-us-medium';

VoiceCatalog _realCatalog() => parseVoiceCatalogString(
    File('assets/voice_catalog.json').readAsStringSync());

// ---------------------------------------------------------------------------
// 最底层假实现
// ---------------------------------------------------------------------------

class _SysTts implements TtsAdapter, TtsAwaitAdapter, TtsSynthAdapter {
  int speakCalls = 0;
  int awaitCalls = 0;
  int synthCalls = 0;

  @override
  Future<String?> getDefaultEngine() async => 'fake-system';
  @override
  Future<List<String>> getEngines() async => const ['fake-system'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => true;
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
  Future<void> stop() async {}
  @override
  Future<bool> speakAndWait(String text) async {
    awaitCalls++;
    return true;
  }

  @override
  Future<bool> synthesizeToFile(String text, String fileName) async {
    synthCalls++;
    return true;
  }
}

class _PackDownloader implements HdVoiceDownloader {
  _PackDownloader();
  final _progress = StreamController<ModelProgress>.broadcast();
  bool ready = false;

  @override
  Stream<ModelProgress> get progress => _progress.stream;
  @override
  Future<bool> isReady() async => ready;
  @override
  Future<String> modelDirPath() async => Directory.systemTemp.path;
  @override
  Future<String> ensureModel() async {
    ready = true;
    return Directory.systemTemp.path;
  }

  @override
  Future<void> resetIncomplete() async {}
  @override
  Future<void> discard() async {
    ready = false;
  }

  @override
  void dispose() {}
}

class _Synth implements HdVoiceSynth {
  int initCalls = 0;
  int synthCalls = 0;
  String? lastDir;
  HdAudio audio =
      HdAudio(Float32List.fromList(List<double>.filled(2205, 0.1)), 22050);

  @override
  Future<void> init(String modelDir) async {
    initCalls++;
    lastDir = modelDir;
  }

  @override
  Future<HdAudio> synthesize(String text, {required double speed}) async {
    synthCalls++;
    return audio;
  }

  @override
  Future<void> dispose() async {}
}

class _Player implements HdVoicePlayer {
  final List<String> played = [];
  int stops = 0;

  @override
  Future<void> playWav(String path) async => played.add(path);
  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> dispose() async {}
}

ModelManifest _manifest(String name, String modelVersion) => ModelManifest(
      name: name,
      modelVersion: modelVersion,
      sha256: List.filled(64, 'a').join(),
      size: 100,
      parts: const [ModelPart('https://example.test/voice.part0', 100)],
    );

List<HdVoiceOption> _packOptions() => [
      HdVoiceOption(
          label: '简洁女声', desc: '', manifest: _manifest(kKristinPackId, 'kristin-medium-1')),
      HdVoiceOption(
          label: '清晰女声', desc: '', manifest: _manifest(kLjspeechPackId, 'ljspeech-medium-2')),
    ];

Future<({HdVoiceService hd, _Synth synth, _Player player, _PackDownloader dl})>
    _buildHd({required bool ready, required bool kristinFirst}) async {
  final dir = Directory.systemTemp.createTempSync('kristin_pack_');
  final dl = _PackDownloader()..ready = ready;
  final synth = _Synth();
  final player = _Player();
  final opts = _packOptions();
  final hd = HdVoiceService(
    isEnabled: () => true,
    setEnabled: (_) async {},
    voices: kristinFirst ? opts : opts.reversed.toList(),
    downloaderFactory: (_) => dl,
    synthFactory: () => synth,
    player: player,
    cacheDir: () async => dir,
  );
  await hd.init();
  return (hd: hd, synth: synth, player: player, dl: dl);
}

class _Kv {
  final Map<String, String> data = <String, String>{};
  Future<String?> read(String k) async => data[k];
  Future<void> write(String k, String v) async => data[k] = v;
  Future<Map<String, String>> readAll() async => Map.unmodifiable(data);
}

Future<VoiceSettings> _settings(VoiceCatalog catalog, _Kv kv,
        {bool devTest = false}) async {
  final s = VoiceSettings(
    catalog: catalog,
    readKv: kv.read,
    writeKv: kv.write,
    readAllKv: kv.readAll,
    devVoiceTestEnabled: devTest,
    devVoiceTestIds: devTest ? const <String>{kDefaultVoiceId, kV3VoiceId} : const <String>{},
  );
  await s.init();
  return s;
}

class _RecordingBackend implements UnifiedVoiceBackend {
  int speakCalls = 0;
  int waitCalls = 0;
  int synthCalls = 0;
  VoiceBinding? lastBinding;
  final List<String> semanticKeys = [];

  @override
  Future<UnifiedVoiceResult> speak(String text,
      {required VoiceBinding? binding,
      required String semanticVoiceKey,
      double? rateFactor}) async {
    speakCalls++;
    lastBinding = binding;
    semanticKeys.add(semanticVoiceKey);
    return UnifiedVoiceResult(
        ok: true, semanticVoiceKey: semanticVoiceKey, engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(String text,
      {required VoiceBinding? binding,
      required String semanticVoiceKey,
      double? rateFactor}) async {
    waitCalls++;
    lastBinding = binding;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(String text, String fullPath,
      {required VoiceBinding? binding,
      required String semanticVoiceKey,
      double? rateFactor}) async {
    synthCalls++;
    lastBinding = binding;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<void> stop() async {}
}

class _PackResources implements VoicePackResources {
  bool isReady = false;
  bool isDownloading = false;
  double? progressValue;
  String? errorValue;
  final List<String> downloads = [];
  final List<String> activates = [];

  @override
  bool ready(String id) => isReady;
  @override
  bool downloading(String id) => isDownloading;
  @override
  double? progress(String id) => progressValue;
  @override
  String? error(String id) => errorValue;
  @override
  Future<void> download(String id, {bool retry = false}) async =>
      downloads.add(id);
  @override
  Future<void> activate(String id) async => activates.add(id);
}

void main() {
  // -------------------------------------------------------------------------
  group('A. 目录与绑定契约', () {
    test('已确认绑定且 modelId 对齐 modelVersion 才映射到发音包', () {
      final c = _realCatalog();
      final v = c.byId(kKristinVoiceId)!;
      final b = v.bindingFor.piperVits!;
      expect(hdPackIdForBinding(_packOptions(), b), kKristinPackId);
      // 包清单里没有对应 modelVersion → 不猜、不按名字凑。
      expect(
          hdPackIdForBinding(
              [_packOptions().last], b), // 只剩 ljspeech-medium-2
          isNull);
      // pending 绑定永不映射。
      expect(
          hdPackIdForBinding(_packOptions(), c.byId(kDefaultVoiceId)!.bindingFor.piperVits),
          isNull);
      // 已确认但缺 modelId → 不映射。
      expect(
          hdPackIdForBinding(
              _packOptions(),
              const VoiceBinding(
                  engine: 'piper_vits', licenseStatus: VoiceLicenseStatus.confirmed)),
          isNull);
      // 非 piper 引擎 → 不映射。
      expect(
          hdPackIdForBinding(
              _packOptions(),
              const VoiceBinding(
                  engine: 'flutter_tts',
                  licenseStatus: VoiceLicenseStatus.confirmed,
                  voiceId: 'x')),
          isNull);
    });
  });

  // -------------------------------------------------------------------------
  group('B. 装配层正式默认兜底（ensureUsableActiveVoice）', () {
    test('新装/升级：默认语义位是 pending 的 V1 → 落到正式音色并持久化', () async {
      final c = _realCatalog();
      final kv = _Kv();
      final s = await _settings(c, kv);
      expect(s.activeVoiceId, kDefaultVoiceId);
      expect(s.activeIsProductionEligible, isFalse);

      expect(await s.ensureUsableActiveVoice(), kKristinVoiceId);
      expect(s.activeVoiceId, kKristinVoiceId);
      expect(kv.data[kActiveVoiceIdKvKey], kKristinVoiceId);
      expect(s.activeIsProductionEligible, isTrue);
      // 幂等：再调不动、不重写。
      kv.data['sentinel'] = '1';
      expect(await s.ensureUsableActiveVoice(), isNull);
      expect(kv.data[kActiveVoiceIdKvKey], kKristinVoiceId);
    });

    test('dev 注入白名单：V1/V3 可选 → 兜底不动，S4 试听语义位保留', () async {
      final c = _realCatalog();
      final kv = _Kv();
      final s = await _settings(c, kv, devTest: true);
      expect(s.activeVoiceId, kDefaultVoiceId);
      expect(await s.ensureUsableActiveVoice(), isNull);
      expect(s.activeVoiceId, kDefaultVoiceId);
    });

    test('dev 未注入白名单：V1/V3 用不了 → 同样落到正式音色', () async {
      final c = _realCatalog();
      final s = await _settings(c, _Kv(), devTest: false);
      expect(await s.ensureUsableActiveVoice(), kKristinVoiceId);
    });

    test('目录里没有正式音色时不伪造：返回 null，仍 fail-closed', () async {
      final onlyPending = parseVoiceCatalogString(
          '{"schemaVersion":1,"defaultVoiceId":"v1_default","voices":[{"id":"v1_default","label":"V1","gender":"female","status":"experimental","license":{"status":"pending"},"bindings":{"flutter_tts":{"engine":"flutter_tts","licenseStatus":"pending"}}}]}');
      final s = await _settings(onlyPending, _Kv());
      expect(await s.ensureUsableActiveVoice(), isNull);
      expect(s.activeVoiceId, 'v1_default');
      expect(s.activeIsProductionEligible, isFalse);
    });
  });

  // -------------------------------------------------------------------------
  group('C. 统一服务：正式音色同样 fail-closed，就绪才放行', () {
    Future<({UnifiedVoiceService svc, VoiceSettings settings, _RecordingBackend b})>
        harness({required bool packReady}) async {
      final c = _realCatalog();
      final s = await _settings(c, _Kv());
      await s.ensureUsableActiveVoice();
      final b = _RecordingBackend();
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => packReady,
        backend: b,
      );
      return (svc: svc, settings: s, b: b);
    }

    test('发音包未下载：needsDownload → resourceUnavailable，backend 零调用', () async {
      final h = await harness(packReady: false);
      expect(h.svc.readiness, VoiceReadiness.needsDownload);
      expect(h.svc.canSpeak, isFalse);
      final r = await h.svc.speak('hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, '音色资源尚未下载');
      expect(h.b.speakCalls, 0);
      // 未就绪不得改名成别的错：不是 pendingLicense（授权已确认，是真缺资源）。
      expect(r.errorCode, isNot(UnifiedVoiceErrorCode.pendingLicense));
    });

    test('发音包已就绪：放行，绑定 = piper_vits + kristin-medium-1', () async {
      final h = await harness(packReady: true);
      expect(h.svc.readiness, VoiceReadiness.ready);
      final r = await h.svc.speak('hello', purpose: VoicePurpose.dynamicSpeech);
      expect(r.ok, isTrue);
      expect(h.b.speakCalls, 1);
      expect(h.b.lastBinding!.engine, 'piper_vits');
      expect(h.b.lastBinding!.modelId, 'kristin-medium-1');
      expect(h.b.semanticKeys.single, 'semantic:$kKristinVoiceId');
    });

    test('意图描述：productionEligible=true / license=confirmed 才允许分发', () async {
      final h = await harness(packReady: true);
      final intent = h.svc.describeSpeechIntent('hello');
      expect(intent['voiceId'], kKristinVoiceId);
      expect(intent['productionEligible'], isTrue);
      expect(intent['licenseStatus'], 'confirmed');
      expect(intent['canSpeak'], isTrue);
    });
  });

  // -------------------------------------------------------------------------
  group('D. 后端身份锁：目录说 A 不得播成 B，离线绑定不得落到系统 TTS', () {
    test('生效包与绑定 modelId 不一致：拒绝并说明原因，不合成不播放', () async {
      // 生效包是 ljspeech-medium-2，但绑定要求 kristin-medium-1。
      final h = await _buildHd(ready: true, kristinFirst: false);
      expect(h.hd.modelTag, 'ljspeech-medium-2');
      final sys = _SysTts();
      final tts = TtsService(adapter: sys, hdVoice: h.hd);
      final backend = LegacyVoiceBackend(tts: tts, hdVoice: h.hd);
      final binding = _realCatalog().byId(kKristinVoiceId)!.bindingFor.piperVits!;

      final r = await backend.speak('hello',
          binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, contains('不一致'));
      expect(h.synth.synthCalls, 0);
      expect(sys.speakCalls, 0);

      final s = await backend.synthesizeToFile(
          'hello', '${Directory.systemTemp.path}/x.wav',
          binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId');
      expect(s.ok, isFalse);
      expect(s.message, contains('不一致'));
      expect(sys.synthCalls, 0);
    });

    test('生效包匹配：speak / speakAndWait / synthesizeToFile 都走离线引擎', () async {
      final h = await _buildHd(ready: true, kristinFirst: true);
      expect(h.hd.modelTag, 'kristin-medium-1');
      final sys = _SysTts();
      final tts = TtsService(adapter: sys, hdVoice: h.hd);
      final backend = LegacyVoiceBackend(tts: tts, hdVoice: h.hd);
      final binding = _realCatalog().byId(kKristinVoiceId)!.bindingFor.piperVits!;

      final r1 = await backend.speak('hello',
          binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId', rateFactor: 1.0);
      expect(r1.ok, isTrue);
      expect(r1.engine, 'piper_vits');
      // 顺序朗读（磨耳朵实时降级）此前无条件落系统引擎；现在必须走离线包。
      final r2 = await backend.speakAndWait('hello there',
          binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId', rateFactor: 1.0);
      expect(r2.ok, isTrue);
      expect(r2.engine, 'piper_vits');
      final out = '${Directory.systemTemp.path}/kristin_${DateTime.now().microsecondsSinceEpoch}.wav';
      final r3 = await backend.synthesizeToFile('hello', out,
          binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId', rateFactor: 1.0);
      expect(r3.ok, isTrue);
      expect(File(out).existsSync(), isTrue);

      expect(sys.speakCalls, 0, reason: '正式离线音色不得落回系统 TTS');
      expect(sys.awaitCalls, 0);
      expect(sys.synthCalls, 0);
      expect(h.synth.synthCalls, 3);
      expect(h.player.played.length, 2);
    });

    test('发音包未就绪：显式失败，不回落系统 TTS', () async {
      final h = await _buildHd(ready: false, kristinFirst: true);
      expect(h.hd.active, isFalse);
      final sys = _SysTts();
      final tts = TtsService(adapter: sys, hdVoice: h.hd);
      final backend = LegacyVoiceBackend(tts: tts, hdVoice: h.hd);
      final binding = _realCatalog().byId(kKristinVoiceId)!.bindingFor.piperVits!;
      for (final r in [
        await backend.speak('hello',
            binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId'),
        await backend.speakAndWait('hello',
            binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId'),
        await backend.synthesizeToFile('hello', '${Directory.systemTemp.path}/y.wav',
            binding: binding, semanticVoiceKey: 'semantic:$kKristinVoiceId'),
      ]) {
        expect(r.ok, isFalse);
        expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
        expect(r.message, '离线音色未就绪');
      }
      expect(sys.speakCalls, 0);
      expect(sys.awaitCalls, 0);
      expect(sys.synthCalls, 0);
    });
  });

  // -------------------------------------------------------------------------
  group('E. prod 全局音色卡：正式音色下载 / 就绪 / 试听', () {
    Future<({VoiceSettings settings, UnifiedVoiceService svc, _RecordingBackend b, _PackResources pack})>
        fixture({required bool packReady}) async {
      final c = _realCatalog();
      final s = await _settings(c, _Kv());
      await s.ensureUsableActiveVoice();
      final b = _RecordingBackend();
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => packReady,
        backend: b,
      );
      return (settings: s, svc: svc, b: b, pack: _PackResources()..isReady = packReady);
    }

    Future<void> pump(WidgetTester tester, VoiceCatalog c,
        ({VoiceSettings settings, UnifiedVoiceService svc, _RecordingBackend b, _PackResources pack}) f) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: GlobalVoiceCard(
            settings: f.settings,
            catalog: c,
            service: f.svc,
            env: AppEnv.prod,
            packResources: f.pack,
          ),
        ),
      ));
    }

    testWidgets('prod 只展示授权已确认的正式音色，未下载时给下载入口', (tester) async {
      final c = _realCatalog();
      final f = await fixture(packReady: false);
      await pump(tester, c, f);
      expect(find.text('Kristin 女声（离线）'), findsOneWidget);
      expect(find.text('V1 女声（默认）'), findsNothing,
          reason: 'pending 语义位不得出现在正式列表');
      expect(find.text('V3 男声（可选）'), findsNothing);
      expect(find.byKey(const Key('voice_download_$kKristinVoiceId')), findsOneWidget);
      expect(find.textContaining('资源未下载'), findsWidgets);
      await tester.tap(find.byKey(const Key('voice_download_$kKristinVoiceId')));
      await tester.pump();
      expect(f.pack.downloads, <String>[kKristinVoiceId]);
      expect(f.b.speakCalls, 0, reason: '没下载完不得假装在播');
    });

    testWidgets('已就绪：可试听，试听走统一入口 audition（不改全局选择）', (tester) async {
      final c = _realCatalog();
      final f = await fixture(packReady: true);
      await pump(tester, c, f);
      expect(find.byKey(const Key('voice_download_$kKristinVoiceId')), findsNothing);
      expect(find.byKey(const Key('voice_audition_$kKristinVoiceId')), findsOneWidget);
      expect(find.textContaining('可用 · 离线已就绪'), findsOneWidget);
      await tester.tap(find.byKey(const Key('voice_audition_$kKristinVoiceId')));
      await tester.pumpAndSettle();
      expect(f.b.speakCalls, 1);
      expect(f.settings.activeVoiceId, kKristinVoiceId);
    });

    testWidgets('点击音色行：写全局语义 ID 并同步激活对应发音包', (tester) async {
      final c = _realCatalog();
      final f = await fixture(packReady: true);
      await pump(tester, c, f);
      await tester.tap(find.text('Kristin 女声（离线）'));
      await tester.pumpAndSettle();
      expect(f.settings.activeVoiceId, kKristinVoiceId);
      expect(f.pack.activates, <String>[kKristinVoiceId]);
    });
  });
}
