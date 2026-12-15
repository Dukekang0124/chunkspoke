// S1-B：统一语音真实委托、pending fail-closed 与 D10 双轴语速契约。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

String _catalogRaw({String license = 'pending', String status = 'experimental'}) =>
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

class _FakeBackend implements UnifiedVoiceBackend {
  _FakeBackend({this.fail = false});

  final bool fail;
  int speakCalls = 0;
  int waitCalls = 0;
  int synthCalls = 0;
  String? lastSemanticKey;
  VoicePurpose? lastPurpose;
  double? lastRateFactor;

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    speakCalls++;
    lastSemanticKey = semanticVoiceKey;
    lastRateFactor = rateFactor;
    return fail
        ? UnifiedVoiceResult.failure(UnifiedVoiceErrorCode.backendFailure,
            message: 'fake failure', semanticVoiceKey: semanticVoiceKey)
        : UnifiedVoiceResult(
            ok: true,
            semanticVoiceKey: semanticVoiceKey,
            engine: binding?.engine);
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    waitCalls++;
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
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<void> stop() async {}
}

Future<VoiceSettings> _settings(VoiceCatalog c) async {
  final kv = <String, String>{};
  final s = VoiceSettings(
    catalog: c,
    readKv: (k) async => kv[k],
    writeKv: (k, v) async => kv[k] = v,
  );
  await s.init();
  return s;
}

void main() {
  group('S1-B 真实播放委托', () {
    test('pending 音色 fail-closed：不调用底层 backend', () async {
      final catalog = parseVoiceCatalogString(_catalogRaw());
      final settings = await _settings(catalog);
      final backend = _FakeBackend();
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => true,
        backend: backend,
      );

      final result = await svc.speak('hello');

      expect(result.ok, isFalse);
      expect(result.errorCode, UnifiedVoiceErrorCode.pendingLicense);
      expect(result.message, contains('授权'));
      expect(backend.speakCalls, 0);
      expect(svc.lastErrorCode, UnifiedVoiceErrorCode.pendingLicense);
    });

    test('confirmed + active + 资源就绪：真实委托到 backend', () async {
      final catalog = parseVoiceCatalogString(
          _catalogRaw(license: 'confirmed', status: 'active'));
      final settings = await _settings(catalog);
      final backend = _FakeBackend();
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => true,
        backend: backend,
      );

      final result = await svc.speak(
        'hello',
        purpose: VoicePurpose.dynamicSpeech,
      );

      expect(result.ok, isTrue);
      expect(backend.speakCalls, 1);
      expect(backend.lastSemanticKey, 'semantic:v1_default');
      expect(result.engine, 'flutter_tts');
      expect(svc.lastResult.ok, isTrue);
    });

    test('backend 失败返回显式错误码，不伪造成功', () async {
      final catalog = parseVoiceCatalogString(
          _catalogRaw(license: 'confirmed', status: 'active'));
      final settings = await _settings(catalog);
      final backend = _FakeBackend(fail: true);
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => true,
        backend: backend,
      );

      final result = await svc.speak('hello');

      expect(result.ok, isFalse);
      expect(result.errorCode, UnifiedVoiceErrorCode.backendFailure);
      expect(svc.lastError, 'fake failure');
    });

    test('selectVoice 只写全局语义 ID', () async {
      final catalog = parseVoiceCatalogString(_catalogRaw());
      final settings = await _settings(catalog);
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => false,
      );
      expect(await svc.selectVoice('v3_male'), isTrue);
      expect(svc.activeVoiceId, 'v3_male');
      expect(svc.voiceKey, 'semantic:v3_male');
      expect(await svc.selectVoice('supplier-voice-id'), isFalse);
      expect(svc.activeVoiceId, 'v3_male');
    });
  });

  group('S1-B D10 双轴语速契约', () {
    test('显式 > 场景 > 全局；非法显式值不污染场景值', () {
      final explicit = resolveVoiceRate(
        purpose: VoicePurpose.article,
        globalFactor: 0.75,
        scenarioFactor: 1.25,
        explicitFactor: 1.5,
      );
      expect(explicit.rate, 1.5);
      expect(explicit.source, VoiceRateSource.explicit);

      final scenario = resolveVoiceRate(
        purpose: VoicePurpose.article,
        globalFactor: 0.75,
        scenarioFactor: 1.25,
        explicitFactor: -1,
      );
      expect(scenario.rate, 1.25);
      expect(scenario.source, VoiceRateSource.scenario);
    });

    test('动态朗读只读全局轴，磨耳朵优先场景轴', () async {
      final catalog = parseVoiceCatalogString(_catalogRaw());
      final settings = await _settings(catalog);
      final policy = VoiceRatePolicy(
        globalFactor: () => 0.75,
        scenarioFactor: (levelKey) => levelKey == 'A1' ? 1.25 : null,
      );
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => false,
        ratePolicy: policy,
      );

      final dynamicRate = svc.resolveRate(VoicePurpose.dynamicSpeech);
      expect(dynamicRate.rate, 0.75);
      expect(dynamicRate.source, VoiceRateSource.global);

      final articleRate =
          svc.resolveRate(VoicePurpose.article, levelKey: 'A1');
      expect(articleRate.rate, 1.25);
      expect(articleRate.source, VoiceRateSource.scenario);

      final otherRate =
          svc.resolveRate(VoicePurpose.article, levelKey: 'B1');
      expect(otherRate.rate, 0.75);
      expect(otherRate.source, VoiceRateSource.global);
    });

    test('全局与场景都非法时回落 1.0，不制造静音', () {
      final result = resolveVoiceRate(
        purpose: VoicePurpose.listeningPick,
        globalFactor: double.nan,
        scenarioFactor: 0,
      );
      expect(result.rate, 1.0);
      expect(result.source, VoiceRateSource.fallback);
    });
  });
}
