// S1-A 统一服务入口测试：初始化、参数传递、语速、错误、资源不可用。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

String _raw({String license = 'pending', String status = 'experimental'}) =>
    jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        for (final id in ['v1_default', 'v3_male'])
          {
            'id': id,
            'label': id,
            'gender': 'female',
            'status': status,
            'license': {'status': license},
            'bindings': {
              'piper_vits': {'engine': 'piper_vits', 'licenseStatus': license}
            },
          }
      ],
    });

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
  group('S1-A 统一语音服务入口', () {
    test('初始化后暴露语义 ID 与语义键，不读取旧 key', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => false,
      );
      expect(svc.activeVoiceId, 'v1_default');
      expect(svc.semanticVoiceKey, 'semantic:v1_default');
      expect(svc.isInitialized, isTrue);
    });

    test('pending 目录：canSpeak=false，不静默启用任何音源', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.readiness, VoiceReadiness.unsupported);
      expect(svc.canSpeak, isFalse);
      expect(svc.isProductionEligible, isFalse);
    });

    test('confirmed + 资源就绪：canSpeak=true', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.readiness, VoiceReadiness.ready);
      expect(svc.canSpeak, isTrue);
      expect(svc.isProductionEligible, isTrue);
    });

    test('confirmed 但资源未就绪：needsDownload', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => false,
      );
      expect(svc.readiness, VoiceReadiness.needsDownload);
      expect(svc.canSpeak, isFalse);
    });

    test('语速归一化：合法值透传、非法值回落 null、听辨 purpose 保留', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.normalizeRate(0.75, VoicePurpose.article).rate, 0.75);
      expect(svc.normalizeRate(null, VoicePurpose.dynamicSpeech).rate, isNull);
      expect(svc.normalizeRate(-1, VoicePurpose.dynamicSpeech).rate, isNull);
      expect(svc.normalizeRate(double.nan, VoicePurpose.dynamicSpeech).rate, isNull);
      final pick = svc.normalizeRate(1.25, VoicePurpose.listeningPick);
      expect(pick.isListeningPick, isTrue);
      expect(pick.rate, 1.25);
    });

    test('意图描述包含全部契约字段，pending 返回 blockReason', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      final intent = svc.describeSpeechIntent(
        'I like apples',
        rate: 1.0,
        purpose: VoicePurpose.dynamicSpeech,
      );
      expect(intent['voiceId'], 'v1_default');
      expect(intent['semanticKey'], 'semantic:v1_default');
      expect(intent['purpose'], 'dynamicSpeech');
      expect(intent['rate'], 1.0);
      expect(intent['textLength'], 13);
      expect(intent['blockReason'], 'unsupported',
          reason: '未授权音色必须显式给出不可用原因，不得静默降级');
      expect(intent['licenseStatus'], 'pending');
    });

    test('切换音色后语义键随之变化，意图同步', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.semanticVoiceKey, 'semantic:v1_default');
      await s.setActiveVoiceId('v3_male');
      expect(svc.semanticVoiceKey, 'semantic:v3_male');
      final intent = svc.describeSpeechIntent('hello');
      expect(intent['voiceId'], 'v3_male');
      expect(intent['blockReason'], isNull);
    });

    test('空文本给出 blockReason，不进入发声', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      final intent = svc.describeSpeechIntent('   ');
      expect(intent['blockReason'], 'empty_text');
      expect(intent['textLength'], 3);
    });

    test('门面不替换业务调用点：仅提供语义契约', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      // 本包不提供直接 speak 委托，避免被误认为"全产品已统一"。
      expect(svc.toString(), isNot(contains('TtsService')));
      expect(svc.semanticVoiceKey.startsWith('semantic:'), isTrue);
    });
  });
}
