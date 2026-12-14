// S1-A 音色目录闸门测试：语义 ID、pending 授权、试听代号不得硬编码。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';

String catalogJson({
  String defaultId = 'v1_default',
  String licenseStatus = 'pending',
  String voiceId = '',
  String modelId = '',
  String status = 'experimental',
}) {
  final binding = <String, dynamic>{
    'engine': 'piper_vits',
    'licenseStatus': licenseStatus,
  };
  if (voiceId.isNotEmpty) binding['voiceId'] = voiceId;
  if (modelId.isNotEmpty) binding['modelId'] = modelId;
  return jsonEncode({
    'schemaVersion': 1,
    'defaultVoiceId': defaultId,
    'voices': [
      {
        'id': 'v1_default',
        'label': 'V1',
        'gender': 'female',
        'status': status,
        'license': {'status': licenseStatus},
        'bindings': {'piper_vits': binding},
      },
      {
        'id': 'v3_male',
        'label': 'V3',
        'gender': 'male',
        'status': status,
        'license': {'status': licenseStatus},
        'bindings': {'piper_vits': binding},
      },
    ],
  });
}

void main() {
  group('S1-A 音色目录解析', () {
    test('解析目录：默认 V1、含 V3 两个语义位', () {
      final catalog = parseVoiceCatalogString(_realCatalogRaw);
      expect(catalog.defaultVoiceId, 'v1_default');
      expect(catalog.voices.length, 2);
      expect(catalog.contains('v1_default'), isTrue);
      expect(catalog.contains('v3_male'), isTrue);
    });

    test('schemaVersion 非 1 拒绝', () {
      expect(
        () => parseVoiceCatalogString(jsonEncode({
          'schemaVersion': 2,
          'voices': [],
        })),
        throwsA(isA<FormatException>()),
      );
    });

    test('重复 id 拒绝 / 默认 id 不在目录拒绝', () {
      expect(
        () => parseVoiceCatalogString(catalogJson().replaceFirst(
            '"id":"v3_male"', '"id":"v1_default"')),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseVoiceCatalogString(
            catalogJson().replaceFirst('"defaultVoiceId":"v1_default"',
                '"defaultVoiceId":"unknown"')),
        throwsA(isA<FormatException>()),
      );
    });

    test('未知音色归一化到默认', () {
      final c = parseVoiceCatalogString(catalogJson());
      expect(c.normalize('not_exist'), 'v1_default');
      expect(c.normalize(null), 'v1_default');
      expect(c.normalize('v3_male'), 'v3_male');
    });
  });

  group('S1-A 授权闸门', () {
    test('pending 目录：正式可选为空，dev 可选全部', () {
      final c = parseVoiceCatalogString(catalogJson());
      expect(c.productionEligible, isEmpty,
          reason: 'G1/G3 未关闭，pending 不得进入正式分发');
      expect(c.selectableFor(env: AppEnv.prod), isEmpty);
      expect(c.selectableFor(env: AppEnv.dev).length, 2);
      for (final v in c.voices) {
        expect(v.isExperimentalOnly, isTrue);
        expect(v.isProductionEligible, isFalse);
      }
    });

    test('confirmed + active 才允许正式分发', () {
      final c = parseVoiceCatalogString(
          catalogJson(licenseStatus: 'confirmed', status: 'active'));
      expect(c.productionEligible.length, 2);
      expect(c.selectableFor(env: AppEnv.prod).length, 2);
      expect(c.voices.first.isProductionEligible, isTrue);
    });

    test('试听代号语义位不得硬编码供应商 Voice ID', () {
      final c = parseVoiceCatalogString(catalogJson(voiceId: 'edge-v1-real'));
      expect(c.integrityIssues, isNotEmpty,
          reason: '未授权试听代号不得写成供应商 ID');
      expect(c.integrityIssues.first, contains('v1_default'));
    });

    test('未授权音色也不得带 modelId', () {
      final c = parseVoiceCatalogString(catalogJson(modelId: 'some-piper-model'));
      expect(c.integrityIssues, isNotEmpty);
    });

    test('内置 fallback 目录同为 pending，不启用任何音源', () {
      final c = VoiceCatalog.fallback();
      expect(c.productionEligible, isEmpty);
      expect(c.integrityIssues, isEmpty);
      expect(c.defaultVoiceId, 'v1_default');
    });
  });

  group('S1-A 语义模型解析', () {
    test('未知 license status 一律按 pending（fail-closed）', () {
      expect(parseVoiceLicenseStatus('confirmed'), VoiceLicenseStatus.confirmed);
      expect(parseVoiceLicenseStatus('CONFIRMED'), VoiceLicenseStatus.confirmed);
      expect(parseVoiceLicenseStatus('unknown'), VoiceLicenseStatus.pending);
      expect(parseVoiceLicenseStatus(null), VoiceLicenseStatus.pending);
    });

    test('VoiceDescriptor 缺 id 拒绝', () {
      expect(
        () => VoiceDescriptor.fromJson(<String, dynamic>{
          'label': 'no id',
          'bindings': <String, dynamic>{},
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

/// 直接嵌入真实目录内容片段，避免测试依赖 rootBundle（需 Flutter binding）。
const String _realCatalogRaw = '''
{
  "schemaVersion": 1,
  "defaultVoiceId": "v1_default",
  "voices": [
    {
      "id": "v1_default",
      "label": "V1",
      "gender": "female",
      "status": "experimental",
      "license": {"status": "pending"},
      "bindings": {"piper_vits": {"engine": "piper_vits", "licenseStatus": "pending"}}
    },
    {
      "id": "v3_male",
      "label": "V3",
      "gender": "male",
      "status": "experimental",
      "license": {"status": "pending"},
      "bindings": {"piper_vits": {"engine": "piper_vits", "licenseStatus": "pending"}}
    }
  ]
}
''';
