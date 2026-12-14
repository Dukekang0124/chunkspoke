// S1-A 全局音色配置测试：初始化 / 默认 / 持久化 / 切换 / 未知值 / 迁移 / 授权状态。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

String _catalogRaw({
  String status = 'pending',
  String voiceStatus = 'experimental',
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
            'status': voiceStatus,
            'license': {'status': status},
            'bindings': {
              'piper_vits': {
                'engine': 'piper_vits',
                'licenseStatus': status,
              }
            },
          }
      ],
    });

class _Kv {
  final Map<String, String> data;
  _Kv([Map<String, String>? seed]) : data = Map<String, String>.from(seed ?? {});

  Future<String?> read(String k) async => data[k];
  Future<void> write(String k, String v) async => data[k] = v;
  Future<Map<String, String>> readAll() async => Map.unmodifiable(data);
}

VoiceSettings _make(_Kv kv, VoiceCatalog catalog,
        {void Function(String, Map<String, dynamic>)? onEvent}) =>
    VoiceSettings(
      catalog: catalog,
      readKv: kv.read,
      writeKv: kv.write,
      readAllKv: kv.readAll,
      onEvent: onEvent,
    );

void main() {
  group('S1-A 迁移纯函数', () {
    final catalog = parseVoiceCatalogString(_catalogRaw());

    test('新 key 合法则幂等使用', () {
      expect(
        resolveMigratedVoiceId({kActiveVoiceIdKvKey: 'v3_male'}, catalog),
        'v3_male',
      );
    });

    test('新 key 非法则回落默认', () {
      expect(
        resolveMigratedVoiceId({kActiveVoiceIdKvKey: 'bogus'}, catalog),
        'v1_default',
      );
    });

    test('旧用户（仅有 hdVoiceId）迁移到 V1 语义位，不伪造供应商映射', () {
      final id = resolveMigratedVoiceId({
        'hdVoiceId': 'hd-voice-piper-en-us-medium',
        'hdVoiceEnabled': 'true',
      }, catalog);
      expect(id, 'v1_default',
          reason: '旧 Piper 音色名不得被当成 V3 正式 Voice ID');
    });

    test('全新安装：全部缺省 → 默认 V1', () {
      expect(resolveMigratedVoiceId({}, catalog), 'v1_default');
    });
  });

  group('S1-A VoiceSettings 行为', () {
    test('初始化：新装默认 V1 并写入新 key，旧 key 不动', () async {
      final kv = _Kv({
        'ttsVoice': 'old-system-voice',
        'hdVoiceId': 'hd-voice-piper-en-us-medium',
        'hdVoiceEnabled': 'true',
        'ttsSpeed': 'slow',
      });
      final s = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      await s.init();
      expect(s.activeVoiceId, 'v1_default');
      expect(kv.data[kActiveVoiceIdKvKey], 'v1_default');
      // 旧 key 只读迁移，一个都不删。
      expect(kv.data['ttsVoice'], 'old-system-voice');
      expect(kv.data['hdVoiceId'], 'hd-voice-piper-en-us-medium');
      expect(kv.data['hdVoiceEnabled'], 'true');
      expect(kv.data['ttsSpeed'], 'slow');
    });

    test('迁移事件只记配置维度、不记文本内容', () async {
      final events = <Map<String, dynamic>>[];
      final kv = _Kv({'hdVoiceId': 'piper-x'});
      final s = _make(kv, parseVoiceCatalogString(_catalogRaw()),
          onEvent: (e, p) => events.add({'event': e, ...p}));
      await s.init();
      expect(events, hasLength(1));
      expect(events.first['event'], kVoiceMigrationEvent);
      expect(events.first['to'], 'v1_default');
      expect(events.first['legacy_hdVoiceId'], 'piper-x');
      expect(events.toString(), isNot(contains('Hello')));
    });

    test('切换音色持久化，ChangeNotifier 通知一次', () async {
      final kv = _Kv();
      final s = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      var notices = 0;
      s.addListener(() => notices++);
      await s.init();
      final ok = await s.setActiveVoiceId('v3_male');
      expect(ok, isTrue);
      expect(s.activeVoiceId, 'v3_male');
      expect(kv.data[kActiveVoiceIdKvKey], 'v3_male');
      expect(notices, 1);
      // 重复设置同一值不产生额外通知。
      expect(await s.setActiveVoiceId('v3_male'), isTrue);
      expect(notices, 1);
    });

    test('未知音色拒绝：不落库、不改内存态', () async {
      final kv = _Kv();
      final s = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      await s.init();
      expect(await s.setActiveVoiceId('bogus'), isFalse);
      expect(s.activeVoiceId, 'v1_default');
      expect(kv.data[kActiveVoiceIdKvKey], 'v1_default');
    });

    test('重启后恢复上次语义选择', () async {
      final kv = _Kv();
      final first = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      await first.init();
      await first.setActiveVoiceId('v3_male');
      final second = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      await second.init();
      expect(second.activeVoiceId, 'v3_male');
    });

    test('pending 音色不允许正式分发，readiness 为 unsupported', () async {
      final kv = _Kv();
      final s = _make(kv, parseVoiceCatalogString(_catalogRaw()));
      await s.init();
      expect(s.activeIsProductionEligible, isFalse);
      expect(s.activeLicenseStatus, VoiceLicenseStatus.pending);
      expect(s.readinessFor(offlinePackReady: true), VoiceReadiness.unsupported,
          reason: '未授权音色即使有本地资源也不得进入 ready');
    });

    test('confirmed 且资源就绪才返回 ready', () async {
      final kv = _Kv();
      final s = _make(
        kv,
        parseVoiceCatalogString(_catalogRaw(
          status: 'confirmed',
          voiceStatus: 'active',
        )),
      );
      await s.init();
      expect(s.activeIsProductionEligible, isTrue);
      expect(s.readinessFor(offlinePackReady: true), VoiceReadiness.ready);
      expect(s.readinessFor(offlinePackReady: false), VoiceReadiness.needsDownload);
    });

    test('读旧配置失败不阻塞启动', () async {
      final kv = _Kv();
      final s = VoiceSettings(
        catalog: parseVoiceCatalogString(_catalogRaw()),
        readKv: kv.read,
        writeKv: kv.write,
        readAllKv: () async => throw StateError('db broken'),
      );
      await s.init();
      expect(s.activeVoiceId, 'v1_default');
    });
  });
}
