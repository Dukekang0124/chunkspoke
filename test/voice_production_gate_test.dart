// 阶段 2 第 1 步：统一语音入口生产可用性守门。
//
// 纪律：原有测试断言一律保留；本文件只新增断言。
// 覆盖：配置层资格闸、readiness 四态与显式文案、统一错误码用户提示、
//       生产/E2E Provider 装配一致性、发版闸对授权/音源/完整性的识别。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/ui/tts_dialogs.dart';

String _raw({
  String license = 'pending',
  String status = 'experimental',
  Map<String, dynamic>? bindings,
}) =>
    jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        for (final id in ['v1_default', 'v3_male'])
          {
            'id': id,
            'label': id,
            'gender': id == 'v3_male' ? 'male' : 'female',
            'status': status,
            'license': {'status': license},
            'bindings': bindings ?? {
              'piper_vits': {
                'engine': 'piper_vits',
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
  group('阶段2-1 配置层音色资格闸', () {
    test('pending 目录：用户主动切换被拒，原因显式且分配状态', () async {
      final catalog = parseVoiceCatalogString(_raw());
      final s = await _settings(catalog);
      expect(s.canUserSelect('v3_male'), isFalse);
      expect(s.selectionIssue('v3_male'), '授权未确认，暂不可用');
      expect(await s.setActiveVoiceId('v3_male'), isTrue,
          reason: '兼容语义：配置迁移/旧测试不因新增闸而失效');
      expect(s.activeVoiceId, 'v3_male',
          reason: '配置层只记录用户偏好，不等于授权通过；播放层仍由目录 fail-closed');
      expect(s.activeIsProductionEligible, isFalse,
          reason: 'pending 音色即使被记录也不得变成正式可用');
    });

    test('confirmed + active：requireEligible=true 才允许切换', () async {
      final catalog = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(catalog);
      expect(s.canUserSelect('v3_male'), isTrue);
      expect(s.selectionIssue('v3_male'), isNull);
      expect(await s.setActiveVoiceId('v3_male', requireEligible: true), isTrue);
      expect(s.activeVoiceId, 'v3_male');
    });

    test('未知音色：资格闸与兼容路径都拒绝，不落库', () async {
      final catalog = parseVoiceCatalogString(_raw());
      final s = await _settings(catalog);
      expect(s.canUserSelect('supplier-voice-id'), isFalse);
      expect(s.selectionIssue('supplier-voice-id'), '音色不在目录中');
      expect(await s.setActiveVoiceId('supplier-voice-id', requireEligible: true),
          isFalse);
      expect(s.activeVoiceId, 'v1_default');
    });

    test('UVS.selectVoice 透传资格闸并给出显式原因', () async {
      final pendingCatalog = parseVoiceCatalogString(_raw());
      final pendingSettings = await _settings(pendingCatalog);
      final pendingSvc = UnifiedVoiceService(
        settings: pendingSettings,
        catalog: pendingCatalog,
        offlinePackReady: () => true,
      );
      expect(
          await pendingSvc.selectVoice('v3_male', requireEligible: true), isFalse);
      expect(pendingSvc.voiceSelectionIssue('v3_male'), '授权未确认，暂不可用');

      final okCatalog = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final okSettings = await _settings(okCatalog);
      final okSvc = UnifiedVoiceService(
        settings: okSettings,
        catalog: okCatalog,
        offlinePackReady: () => true,
      );
      expect(await okSvc.selectVoice('v3_male', requireEligible: true), isTrue);
      expect(okSvc.activeVoiceId, 'v3_male');
    });
  });

  group('阶段2-1 readiness 四态与显式文案', () {
    test('pending：即使声明资源就绪也保持 unsupported，canSpeak=false', () async {
      final c = parseVoiceCatalogString(_raw());
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.readiness, VoiceReadiness.unsupported);
      expect(svc.canSpeak, isFalse);
      final r = await svc.speak('hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.pendingLicense);
    });

    test('资源未下载：needsDownload，文案明确且不进入 backend', () async {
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
      final r = await svc.speakAndWait('hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, contains('尚未下载'));
    });

    test('完整性校验失败：failed，文案与「未下载」可区分', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
        resourceFailed: () => true,
      );
      expect(svc.readiness, VoiceReadiness.failed);
      final r = await svc.speak('hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.resourceUnavailable);
      expect(r.message, contains('校验失败'));
      expect(r.message, isNot(contains('尚未下载')));
    });

    test('无引擎绑定：unsupported，不静默改用别的引擎', () async {
      final c = parseVoiceCatalogString(_raw(
        license: 'confirmed',
        status: 'active',
        bindings: <String, dynamic>{},
      ));
      final s = await _settings(c);
      final svc = UnifiedVoiceService(
        settings: s,
        catalog: c,
        offlinePackReady: () => true,
      );
      expect(svc.readiness, VoiceReadiness.unsupported);
      final r = await svc.speak('hello');
      expect(r.ok, isFalse);
      expect(r.message, contains('没有可用引擎绑定'));
    });
  });

  group('阶段2-1 统一错误码 → 用户提示', () {
    test('授权/资源错误不被误判为系统 TTS 引擎问题', () {
      for (final code in [
        UnifiedVoiceErrorCode.pendingLicense,
        UnifiedVoiceErrorCode.resourceUnavailable,
        UnifiedVoiceErrorCode.unsupportedVoice,
        UnifiedVoiceErrorCode.notInitialized,
      ]) {
        expect(isVoiceIssue(code), isTrue, reason: code.name);
        expect(voiceIssueMessage(code).reason, contains('不会自动换成其他声音'));
      }
      // 阶段2 原断言 backendFailure/backendUnavailable 不属于 voiceIssue；
      // S4 接入后这两个码承载的是 Edge 在线音色的后端失败（网络/令牌/合成/
      // 播放器中断），绝不能被当成 Android 系统 TTS 引擎问题去引导装/切引擎，
      // 因此随修复演进为「属于音色问题」。详见
      // ChunkSpoke-S4播放失败专项修复-2026-12-18/01-只读诊断证据报告.md。
      for (final code in [
        UnifiedVoiceErrorCode.backendUnavailable,
        UnifiedVoiceErrorCode.backendFailure,
      ]) {
        expect(isVoiceIssue(code), isTrue, reason: code.name);
      }
      for (final code in [UnifiedVoiceErrorCode.none]) {
        expect(isVoiceIssue(code), isFalse, reason: code.name);
      }
      expect(isVoiceIssue(null), isFalse);
    });
  });

  group('阶段2-1 生产装配与发版闸静态守门', () {
    test('main.dart 与 main_e2e.dart 注册同一组统一语音 Provider', () {
      final prod = File('lib/main.dart').readAsStringSync();
      final e2e = File('lib/main_e2e.dart').readAsStringSync();
      for (final needle in [
        'Provider<VoiceCatalog>.value',
        'Provider<UnifiedVoiceService>.value',
        'ChangeNotifierProvider<VoiceSettings>.value',
      ]) {
        expect(prod.contains(needle), isTrue, reason: 'main.dart 缺 $needle');
        expect(e2e.contains(needle), isTrue, reason: 'main_e2e.dart 缺 $needle');
      }
    });

    test('两个入口都不硬编码 offlinePackReady=true', () {
      final prod = File('lib/main.dart').readAsStringSync();
      final e2e = File('lib/main_e2e.dart').readAsStringSync();
      for (final src in [prod, e2e]) {
        expect(src.contains('offlinePackReady: () => true'), isFalse);
      }
    });

    test('发版闸识别音色目录授权 / 音源 / 完整性风险', () {
      final gate = File('tools/release_gate.py').readAsStringSync();
      expect(gate.contains('check_voice_catalog'), isTrue);
      expect(gate.contains('assets/voice_catalog.json'), isTrue);
      expect(gate.contains('试听语义位不得硬编码供应商'), isTrue);
      expect(gate.contains('status=active 但 license'), isTrue);
    });
  });
}
