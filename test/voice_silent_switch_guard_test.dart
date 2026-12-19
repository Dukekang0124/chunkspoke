// 阶段2-2：静默换声收敛守门。
//
// 既有测试把旧层的「高清失败回落系统」「首选音色无声 clearVoice 重试」
// 「删除生效音色回落另一已装音色」当作产品契约，任务书禁止删除这些断言。
// 本文件不改这些行为，只守住三条新契约：
//   1) 统一入口失败时绝不改写用户所选语义音色；
//   2) 统一服务与统一适配器内不出现 clearVoice/自动换声调用；
//   3) 旧层真实发生的音色改写必须带显式标记，可被埋点与 UI 识别。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

String _raw({String license = 'confirmed', String status = 'active'}) =>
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
              'flutter_tts': {
                'engine': 'flutter_tts',
                'licenseStatus': license,
              }
            },
          }
      ],
    });

Future<VoiceSettings> _settings(VoiceCatalog catalog) async {
  final kv = <String, String>{};
  final s = VoiceSettings(
    catalog: catalog,
    readKv: (k) async => kv[k],
    writeKv: (k, v) async => kv[k] = v,
  );
  await s.init();
  return s;
}

void main() {
  group('阶段2-2 统一入口不改写用户音色', () {
    test('backend 失败 / 缺 binding：activeVoiceId 与 semanticVoiceKey 不变', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
        // 故意不注入 backend：失败必须显式，不得改选其他音色自救。
      );
      expect(await svc.selectVoice('v3_male', requireEligible: true), isTrue);
      final before = svc.activeVoiceId;
      final keyBefore = svc.semanticVoiceKey;

      final r = await svc.speak('hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.backendUnavailable);
      expect(svc.activeVoiceId, before);
      expect(svc.semanticVoiceKey, keyBefore);
    });

    test('授权 pending：不因为失败而切到另一个音色', () async {
      final c = parseVoiceCatalogString(_raw(license: 'pending', status: 'experimental'));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      final before = svc.activeVoiceId;
      final r = await svc.speak('hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.pendingLicense);
      expect(svc.activeVoiceId, before);
    });
  });

  group('阶段2-2 统一层不含自动换声调用', () {
    test('UVS 与统一适配器都不调用 clearVoice / selectVoice', () {
      final service = File('lib/services/voice/unified_voice_service.dart')
          .readAsStringSync();
      final backend = File('lib/services/voice/unified_voice_backend.dart')
          .readAsStringSync();
      for (final src in [service, backend]) {
        expect(src.contains('clearVoice('), isFalse);
        // UVS 自身提供 selectVoice 定义（用户主动入口）；禁止的是「调用」别的服务换声。
        expect(src.contains('.selectVoice('), isFalse);
      }
    });
  });

  group('阶段2-2 旧层音色改写显式化', () {
    test('两类 fallback 事件都带 userVoiceOverridden 标记', () {
      final loaders = File('lib/services/loaders.dart').readAsStringSync();
      final hd = File('lib/services/hd_voice.dart').readAsStringSync();
      expect(loaders.contains("cb('tts_hd_fallback'"), isTrue);
      expect(loaders.contains("'userVoiceOverridden': true"), isTrue);
      expect(hd.contains("_emit('hd_voice_fallback'"), isTrue);
      expect(hd.contains("'userVoiceOverridden': true"), isTrue);
    });

    test('TtsService 暴露 lastVoiceOverridden 供 UI 告知实际发声', () {
      final src = File('lib/services/loaders.dart').readAsStringSync();
      expect(src.contains('bool get lastVoiceOverridden'), isTrue);
    });
  });
}
