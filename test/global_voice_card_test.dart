// S1-B 设置页统一入口测试：语义名、pending 不可绕过、状态一致。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/ui/global_voice_card.dart';

String _catalogRaw({String license = 'pending', String status = 'experimental'}) =>
    jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        for (final id in ['v1_default', 'v3_male'])
          {
            'id': id,
            'label': id == 'v1_default' ? 'V1 女声（默认）' : 'V3 男声（可选）',
            'gender': id == 'v1_default' ? 'female' : 'male',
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

Future<void> _pumpCard(
  WidgetTester tester, {
  required VoiceCatalog catalog,
  required VoiceSettings settings,
  required AppEnv env,
}) async {
  final service = UnifiedVoiceService(
    settings: settings,
    catalog: catalog,
    offlinePackReady: () => false,
  );
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: GlobalVoiceCard(
        settings: settings,
        catalog: catalog,
        service: service,
        env: env,
      ),
    ),
  ));
}

void main() {
  testWidgets('prod pending：没有可选音色，显示明确原因', (tester) async {
    final catalog = parseVoiceCatalogString(_catalogRaw());
    final settings = await _settings(catalog);
    await _pumpCard(tester,
        catalog: catalog, settings: settings, env: AppEnv.prod);

    expect(find.text('正式音色准备中，当前没有可选音色。学习流程仍可正常使用。'),
        findsOneWidget);
    expect(find.text('V1 女声（默认）'), findsNothing);
    expect(find.text('V3 男声（可选）'), findsNothing);
    expect(settings.activeVoiceId, 'v1_default');
  });

  testWidgets('dev pending：显示语义名但不可点击，不能绕过授权', (tester) async {
    final catalog = parseVoiceCatalogString(_catalogRaw());
    final settings = await _settings(catalog);
    await _pumpCard(tester,
        catalog: catalog, settings: settings, env: AppEnv.dev);

    expect(find.text('V1 女声（默认）'), findsOneWidget);
    expect(find.text('V3 男声（可选）'), findsOneWidget);
    expect(find.text('授权未确认，暂不可用'), findsWidgets);
    await tester.tap(find.text('V3 男声（可选）'));
    await tester.pump();
    expect(settings.activeVoiceId, 'v1_default');
  });

  testWidgets('confirmed + active：语义选择写入 activeVoiceId', (tester) async {
    final catalog = parseVoiceCatalogString(
        _catalogRaw(license: 'confirmed', status: 'active'));
    final settings = await _settings(catalog);
    await _pumpCard(tester,
        catalog: catalog, settings: settings, env: AppEnv.dev);

    await tester.tap(find.text('V3 男声（可选）'));
    await tester.pumpAndSettle();
    expect(settings.activeVoiceId, 'v3_male');
  });

  testWidgets('UI 不展示供应商 Voice ID 或模型 ID', (tester) async {
    final catalog = parseVoiceCatalogString(_catalogRaw());
    final settings = await _settings(catalog);
    await _pumpCard(tester,
        catalog: catalog, settings: settings, env: AppEnv.dev);

    for (final text in ['voiceId', 'modelId', 'piper', 'edge-']) {
      expect(find.textContaining(text), findsNothing);
    }
  });
}
