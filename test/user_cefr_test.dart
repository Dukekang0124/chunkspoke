// 阶段4 G2：用户英语水平设置专项测试。
//
// 钉死产品规则：
// - 新用户/跳过后为「未选择」，不为任何内容推断等级；
// - 四个产品展示档可写入、可修改、可清除，跨会话持久化；
// - 脏值一律回落未选择；
// - 只写偏好 kv，不改 completedLevels / ttsSpeed / seenFtue / 原始数据；
// - 首启第4页提供四级与「先不选」，跳过按钮不写英语水平 kv；
// - 设置页可随时修改并立即回显。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/screens/onboarding_screen.dart';
import 'package:chunkspoke_flutter/screens/settings.dart';
import 'package:chunkspoke_flutter/services/cefr_mapping.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/hd_voice.dart';
import 'package:chunkspoke_flutter/services/hd_voice_types.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/theme_provider.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/services/vosk_model.dart';

class _FakeHdDownloader implements HdVoiceDownloader {
  @override
  Stream<ModelProgress> get progress => const Stream<ModelProgress>.empty();
  @override
  Future<bool> isReady() async => false;
  @override
  Future<String> modelDirPath() async => '';
  @override
  Future<String> ensureModel() async => '';
  @override
  Future<void> resetIncomplete() async {}
  @override
  Future<void> discard() async {}
  @override
  void dispose() {}
}

class _FakeTtsAdapter implements TtsAdapter {
  @override
  Future<String?> getDefaultEngine() async => 'com.google.android.tts';
  @override
  Future<List<String>> getEngines() async => ['com.google.android.tts'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => lang == 'en-US';
  @override
  Future<bool> setLanguage(String lang) async => lang == 'en-US';
  @override
  Future<void> setEngine(String engine) async {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<int> speak(String text) async => 1;
  @override
  Future<void> stop() async {}
}

class _NoopBackend implements UnifiedVoiceBackend {
  @override
  Future<UnifiedVoiceResult> speak(String text,
          {required VoiceBinding? binding,
          required String semanticVoiceKey,
          double? rateFactor}) async =>
      const UnifiedVoiceResult(ok: true);
  @override
  Future<UnifiedVoiceResult> speakAndWait(String text,
          {required VoiceBinding? binding,
          required String semanticVoiceKey,
          double? rateFactor}) async =>
      const UnifiedVoiceResult(ok: true);
  @override
  Future<UnifiedVoiceResult> synthesizeToFile(String text, String fullPath,
          {required VoiceBinding? binding,
          required String semanticVoiceKey,
          double? rateFactor}) async =>
      const UnifiedVoiceResult(ok: true);
  @override
  Future<void> stop() async {}
}

String _voiceCatalogRaw() => jsonEncodeCatalog();

String jsonEncodeCatalog() {
  // 直接拼字符串，避免测试依赖额外序列化辅助。
  return '{"schemaVersion":1,"defaultVoiceId":"v1_default","voices":['
      '{"id":"v1_default","label":"V1 女声（默认）","gender":"female",'
      '"status":"active","license":{"status":"confirmed"},'
      '"bindings":{"flutter_tts":{"engine":"flutter_tts",'
      '"licenseStatus":"confirmed"}}}]}';
}

/// 阶段3踩坑：sqflite_common_ffi 下 :memory: 会跨实例共享，
/// 因此每个夹具用独立临时文件库。
class _Fixture {
  final Directory dir;
  final ProgressService progress;
  _Fixture(this.dir, this.progress);
  void dispose() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

Future<_Fixture> _newFixture() async {
  final dir = Directory.systemTemp.createTempSync('g2_user_cefr_');
  final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
  await p.init();
  return _Fixture(dir, p);
}

void main() {
  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  group('G2 数据层：英语水平偏好 kv', () {
    test('新用户与跳过态都是未选择，不推断任何等级', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      expect(f.progress.userCefr, isNull);
      expect(f.progress.userCefr?.name, isNull);
    });

    test('四个产品展示档可写入并回读', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      for (final lv in productLevels) {
        await f.progress.setUserCefr(lv);
        expect(f.progress.userCefr, lv, reason: '${lv.name} 写入后必须原样回读');
      }
    });

    test('可清除为未选择，清除不是第五档', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      await f.progress.setUserCefr(ProductLevel.b2plus);
      await f.progress.clearUserCefr();
      expect(f.progress.userCefr, isNull);
      expect(productLevels.length, 4);
    });

    test('跨实例重启持久化', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      await f.progress.setUserCefr(ProductLevel.a2);
      final reopened = ProgressService(db: AppDatabase(path: '${f.dir.path}/p.db'));
      await reopened.init();
      expect(reopened.userCefr, ProductLevel.a2);
    });

    test('脏值一律回落未选择，不猜测、不并档', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      // 'a1 ' 属于合法的大小写/空白容错，不在脏值之列。
      for (final dirty in ['C1', 'B2', 'b2+', 'english', '?', 'Z9', 'A1 入门']) {
        await f.progress.database.setKv('userCefr', dirty);
        // 重新 init 才会把磁盘值灌入缓存，模拟真实重启。
        final reopened =
            ProgressService(db: AppDatabase(path: '${f.dir.path}/p.db'));
        await reopened.init();
        expect(reopened.userCefr, isNull, reason: '脏值 $dirty 不得被推断为等级');
      }
    });

    test('只写偏好 kv：不改关卡进度、语速、首启标记', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      await f.progress.setSeenFtue(true);
      await f.progress.setTtsSpeed(TtsSpeed.slow);
      await f.progress.markCompleted('G-L0-01');
      final beforeCompleted = f.progress.completedLevels;
      final beforeSpeed = f.progress.ttsSpeed;
      await f.progress.setUserCefr(ProductLevel.b1);
      await f.progress.clearUserCefr();
      expect(f.progress.completedLevels, beforeCompleted);
      expect(f.progress.ttsSpeed, beforeSpeed);
      expect(f.progress.seenFtue, isTrue);
    });

    test('存储键与产品展示档一一对应，大小写空白容错', () async {
      final f = await _newFixture();
      addTearDown(f.dispose);
      for (final lv in productLevels) {
        expect(productLevelFromKey(productLevelKey(lv)), lv);
        expect(productLevelFromKey(' ${productLevelKey(lv).toUpperCase()} '), lv);
      }
      for (final dirty in [null, '', 'C1', 'B2', '待整理']) {
        expect(productLevelFromKey(dirty), isNull);
      }
    });
  });

  group('G2 首启：四级选择与可跳过', () {
    testWidgets('第4页提供四级与先不选，点选后写入偏好，跳过不写偏好', (tester) async {
      // DB / 平台通道必须在真实事件循环里跑，否则 fake-async 下永不完成。
      late _Fixture f;
      late TtsService tts;
      await tester.runAsync(() async {
        f = await _newFixture();
        tts = TtsService(adapter: _FakeTtsAdapter());
        await tts.init();
      });
      addTearDown(f.dispose);

      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ProgressService>.value(value: f.progress),
          Provider<TtsService>.value(value: tts),
        ],
        child: const MaterialApp(home: OnboardingScreen()),
      ));
      await tester.pumpAndSettle();

      // 前三页不变，第四页才是英语水平。
      expect(find.text('你现在大概在什么水平？'), findsNothing);
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('下一步'));
        await tester.pumpAndSettle();
      }
      expect(find.text('你现在大概在什么水平？'), findsOneWidget);
      expect(find.text('跳过'), findsOneWidget);
      for (final lv in productLevels) {
        expect(find.text(productLabel(lv)), findsOneWidget,
            reason: '首启必须提供 ${lv.name}');
      }
      expect(find.text('先不选'), findsOneWidget);

      // 选 B2+ → kv 落库。真实 DB 写入走 runAsync。
      await tester.tap(find.text('B2+ 进阶'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(f.progress.userCefr, ProductLevel.b2plus);

      // 先不选 → 清空，仍是可选而非第五档。
      await tester.tap(find.text('先不选'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(f.progress.userCefr, isNull);
    });

    test('跳过按钮链路不写英语水平 kv（结构性保护）', () {
      final src = File('lib/screens/onboarding_screen.dart').readAsStringSync();
      final start = src.indexOf('Future<void> _goNext');
      final end = src.indexOf('\n  @override', start);
      final body = src.substring(start, end);
      expect(body.contains('setUserCefr'), isFalse,
          reason: '跳过/完成引导不得顺带写英语水平偏好');
      expect(src.contains('onPressed: () => _goNext(false)'), isTrue,
          reason: '跳过必须仍走 _goNext(false)');
    });
  });

  group('G2 设置页：随时修改', () {
    testWidgets('设置页展示英语水平卡，切换后立即写 kv', (tester) async {
      late _Fixture f;
      late TtsService tts;
      await tester.runAsync(() async {
        f = await _newFixture();
        await f.progress.setUserCefr(ProductLevel.a1);
        tts = TtsService(adapter: _FakeTtsAdapter());
        await tts.init();
      });
      addTearDown(f.dispose);
      final hd = HdVoiceService(
        isEnabled: () => false,
        setEnabled: (_) async {},
        downloader: _FakeHdDownloader(),
      );
      final catalog = parseVoiceCatalogString(_voiceCatalogRaw());
      final voiceKv = <String, String>{};
      final settings = VoiceSettings(
        catalog: catalog,
        readKv: (k) async => voiceKv[k],
        writeKv: (k, v) async => voiceKv[k] = v,
      );
      await settings.init();
      final unified = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => false,
        backend: _NoopBackend(),
      );

      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ProgressService>.value(value: f.progress),
          Provider<TtsService>.value(value: tts),
          ChangeNotifierProvider<HdVoiceService>.value(value: hd),
          ChangeNotifierProvider<ThemeProvider>.value(
              value: ThemeProvider(
                  initialId: f.progress.appThemeId,
                  initialMode: f.progress.appThemeMode,
                  persistId: f.progress.setAppThemeId,
                  persistMode: f.progress.setAppThemeMode)),
          Provider<VoiceCatalog>.value(value: catalog),
          Provider<UnifiedVoiceService>.value(value: unified),
          ChangeNotifierProvider<VoiceSettings>.value(value: settings),
        ],
        child: const MaterialApp(home: SettingsScreen()),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('我的英语水平'), findsOneWidget);
      expect(find.text('A1 入门'), findsOneWidget,
          reason: '已选 A1 的首启用户回显必须在设置页可见');
      await tester.ensureVisible(find.text('B2+ 进阶'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('B2+ 进阶'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();
      expect(f.progress.userCefr, ProductLevel.b2plus);
      // 修改偏好不影响原有语速与关卡数据。
      expect(f.progress.ttsSpeed, TtsSpeed.normal);
      expect(f.progress.completedLevels, isEmpty);
      // logEvent 内部还有一次 sqflite 事务写入，fake zone 会排队 10s timer；
      // 显式推进时间让它落地，避免 widget tree dispose 时残留 pending timer。
      await tester.pump(const Duration(seconds: 11));
    });
  });
}
