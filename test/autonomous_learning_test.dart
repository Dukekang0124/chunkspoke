// 阶段4 G4：自主选择学习专项测试。
//
// 钉死规则：
// - 自主只绕关卡进度门（前一关 80%），不绕 license_state.allowsLevel；
// - 自主完成不写 completedLevels、不改关卡解锁数据；
// - 块级学习记录与复习排期照走既有数据模型；
// - 默认（非自主）入口行为逐字不变。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/screens/level.dart';
import 'package:chunkspoke_flutter/screens/map.dart';
import 'package:chunkspoke_flutter/services/autonomous_learning.dart';
import 'package:chunkspoke_flutter/services/chunk_asset.dart';
import 'package:chunkspoke_flutter/services/chunk_progress.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/license_state.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/scene_progression.dart';
import 'package:chunkspoke_flutter/services/state_machine.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';

class _FakeTts implements TtsAdapter {
  @override
  Future<String?> getDefaultEngine() async => null;
  @override
  Future<List<String>> getEngines() async => const [];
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

const _catalogRaw = '''{"schemaVersion":1,"defaultVoiceId":"v1_default","voices":[{"id":"v1_default","label":"V1 女声（默认）","gender":"female","status":"active","license":{"status":"confirmed"},"bindings":{"flutter_tts":{"engine":"flutter_tts","licenseStatus":"confirmed"}}}]}''';

Level _level(String id, String theme, int count) => Level(
      id: id,
      theme: theme,
      sceneImage: '',
      cefr: 'A1',
      chunks: List.generate(
        count,
        (i) => Chunk.fromJson({
          'id': '${id.toLowerCase()}$i',
          'text': '$id chunk $i',
          'type': 'content',
          'meaningCN': '',
        }),
      ),
    );

Future<void> _master(ChunkProgressStore store, String id) async {
  await store.applyEvent(id, ChunkEvent.assembleCorrect);
  await store.applyEvent(id, ChunkEvent.dragCorrect);
  await store.applyEvent(id, ChunkEvent.accuracyPass, accuracy: 90);
  await store.applyEvent(id, ChunkEvent.speakSuccess,
      accuracy: 95, fourStarsGreen: true, enforceFourStars: true);
  for (var i = 0; i < 4; i++) {
    await store.applyEvent(id, ChunkEvent.speakSuccess,
        accuracy: 95, review: true);
  }
}

Widget _app(
  ProgressService progress,
  ContentPack content, {
  LicenseState? license,
  required TtsService tts,
  required UnifiedVoiceService voice,
}) =>
    MultiProvider(
      providers: [
        Provider<ProgressService>.value(value: progress),
        Provider<ContentPack>.value(value: content),
        Provider<LicenseState?>.value(value: license),
        Provider<TtsService>.value(value: tts),
        Provider<UnifiedVoiceService>.value(value: voice),
      ],
      child: const MaterialApp(home: MapScreen()),
    );

Future<void> _pumpUntil(WidgetTester tester, Finder finder,
    {int tries = 100}) async {
  for (var i = 0; i < tries; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty) return;
  }
  fail('等待超时：$finder');
}

void main() {
  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  // MapScreen 读的是可空 Provider<LicenseState?>；测试需要注入具体 ChangeNotifier，
  // provider 包的 debug 检查会误报，按既有 main 的 nullable 用法在本测试关闭。
  Provider.debugCheckInvalidValueType = null;

  group('G4 门控纯函数', () {
    test('自主绕进度门，但不绕授权墙', () {
      expect(
          canEnterScene(
              progressUnlocked: false, licenseLocked: false, autonomous: false),
          isFalse,
          reason: '非自主仍按原进度门');
      expect(
          canEnterScene(
              progressUnlocked: false, licenseLocked: false, autonomous: true),
          isTrue,
          reason: '自主可直接学未解锁关卡');
      expect(
          canEnterScene(
              progressUnlocked: true, licenseLocked: true, autonomous: true),
          isFalse,
          reason: '授权墙不可绕过');
      expect(
          canEnterScene(
              progressUnlocked: true, licenseLocked: false, autonomous: false),
          isTrue);
    });

    test('LicenseState.allowsLevel 仍作为唯一商业授权入口', () {
      final db = AppDatabase(path: inMemoryDatabasePath);
      final free = LicenseState(db: db, legacyEligible: false, secrets: const []);
      expect(free.allowsLevel(0), isTrue);
      expect(free.allowsLevel(7), isFalse);
      expect(
          canEnterContent(
              progressUnlocked: true, autonomous: true, levelIndex: 7, license: free),
          isFalse);
    });

    test('自主完成不写 completedLevels', () {
      expect(shouldMarkLevelCompleted(autonomous: false), isTrue);
      expect(shouldMarkLevelCompleted(autonomous: true), isFalse);
    });
  });

  group('G4 学习记录不回归', () {
    test('自主学习的块级记录正常落库，completedLevels 不被写入', () async {
      final dir = Directory.systemTemp.createTempSync('g4_records');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
      await p.init();
      final lv = _level('B', 'Asking', 3);
      final id = lv.chunks.first.id;

      // 模拟自主进入未解锁 B 后完成练习：块级事件照常写。
      await _master(p.chunkStore, id);
      final row = await p.chunkStore.get(id);
      expect(row.assetState, ChunkAssetState.mastered);
      expect(row.level, ChunkLevel.mastered);
      // 门控未解锁的 B 不走 markCompleted。
      if (shouldMarkLevelCompleted(autonomous: true)) {
        await p.markCompleted(lv.id);
      }
      expect(p.completedLevels, isEmpty);
      // 原有关卡解锁算法仍按 mastered 动态派生，B 自身未被「标记完成」伪造。
      expect(isSceneUnlocked([lv], 0, {id}), isTrue);
    });

    test('完整链路：自主进未解锁 C → 块级 mastered → 既有 80% 算法 → D 解锁，前置关卡不回写', () async {
      final dir = Directory.systemTemp.createTempSync('g4_full_chain');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
      await p.init();
      // 四关各 5 块：80% 门槛 = ceil(4) = 4 块。C 是 G，D 是 G+1。
      final levels = [
        _level('A', 'Greetings', 5),
        _level('B', 'Asking', 5),
        _level('C', 'Coffee', 5),
        _level('D', 'Travel', 5),
      ];
      const cIndex = 2;
      final target = levels[cIndex];
      final targetChunks = target.chunks.take(sceneUnlockTarget(target)).toList();

      // 1) 自主门前：进度门锁住 C，自主开关放行，商业授权仍单独判。
      final progressUnlocked = isSceneUnlocked(levels, cIndex, const {});
      expect(progressUnlocked, isFalse, reason: 'C 在前一关 0/5 时原本锁住');
      expect(
          canEnterScene(
              progressUnlocked: progressUnlocked,
              licenseLocked: false,
              autonomous: false),
          isFalse);
      expect(
          canEnterScene(
              progressUnlocked: progressUnlocked,
              licenseLocked: false,
              autonomous: true),
          isTrue, reason: '自主只绕这道进度门');

      // 2) 完成块级学习：真实写 chunks 表，level=mastered。
      for (final c in targetChunks) {
        await _master(p.chunkStore, c.id);
      }
      // 3) 地图刷新读真源：allMasteredKeys 与既有 isSceneUnlocked 原样消费。
      final mastered = (await p.chunkStore.allMasteredKeys()).toSet();
      expect(mastered, targetChunks.map((c) => c.id).toSet());

      // 4) G+1 依既有 80% 算法自然解锁。
      expect(masteredInLevel(target, mastered) >= target.chunks.length * kSceneUnlockRatio,
          isTrue);
      expect(isSceneUnlocked(levels, cIndex + 1, mastered), isTrue,
          reason: 'C 达 4/5 → D 按既有 80% 算法解锁');

      // 5) G 自身与之前关卡不因自主而回写解锁；completedLevels 保持空。
      expect(isSceneUnlocked(levels, cIndex, mastered), isFalse,
          reason: 'B 仍 0/5，C 不应被标记为已完成');
      expect(isSceneUnlocked(levels, cIndex - 1, mastered), isFalse,
          reason: 'C 之前的关卡不自动解锁');
      if (shouldMarkLevelCompleted(autonomous: true)) {
        await p.markCompleted(target.id);
      }
      expect(p.completedLevels, isEmpty,
          reason: '自主完成不写 completedLevels');
    });
  });

  group('G4 地图页自主入口', () {
    testWidgets('开关打开后可直接进未解锁关卡', (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('g4_map_ui');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });

      await tester.runAsync(() async {
        final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
        await p.init();
        // 9 关：B(index 1) 未解锁但免费；H(index 7) 是授权墙外。
        final levels = [
          _level('A', 'Greetings', 12),
          _level('B', 'Asking for things', 12),
          for (var i = 2; i < 9; i++) _level('L$i', 'Topic $i', 2),
        ];
        final content = ContentPack(version: 'test', levels: levels);
        final lic = LicenseState(
            db: p.database, legacyEligible: false, secrets: const []);
        final tts = TtsService(adapter: _FakeTts());
        await tts.init();
        final catalog = parseVoiceCatalogString(_catalogRaw);
        final voiceKv = <String, String>{};
        final voiceSettings = VoiceSettings(
          catalog: catalog,
          readKv: (k) async => voiceKv[k],
          writeKv: (k, v) async => voiceKv[k] = v,
        );
        await voiceSettings.init();
        final voice = UnifiedVoiceService(
          settings: voiceSettings,
          catalog: catalog,
          offlinePackReady: () => false,
          backend: _NoopBackend(),
        );

        await tester.pumpWidget(_app(
          p,
          content,
          license: lic,
          tts: tts,
          voice: voice,
        ));
        await _pumpUntil(tester, find.byKey(const Key('autonomous_mode_card')));

        // 默认：B 仍被进度门拦，提示照旧。
        await tester.tap(find.text('索取东西'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.textContaining('先完成「打招呼」'), findsOneWidget);
        expect(find.byType(LevelScreen), findsNothing);

        // 打开自主开关：进度门被跳过，进入关卡页。
        await tester.tap(find.byKey(const Key('autonomous_mode_switch')));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.text('索取东西'));
        // LevelScreen 内有持续动画，pumpAndSettle 会超时，按实际路由出现判定。
        await _pumpUntil(tester, find.byType(LevelScreen));
        expect(find.byType(LevelScreen), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 400));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });

    testWidgets('自主模式仍被授权墙拦住：G 起关卡不给进', (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('g4_license_wall');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });

      await tester.runAsync(() async {
        final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
        await p.init();
        final levels = [
          _level('A', 'Greetings', 2),
          for (var i = 1; i < 9; i++) _level('L$i', 'Topic $i', 2),
        ];
        final content = ContentPack(version: 'test', levels: levels);
        final lic = LicenseState(
            db: p.database, legacyEligible: false, secrets: const []);
        final tts = TtsService(adapter: _FakeTts());
        await tts.init();
        final catalog = parseVoiceCatalogString(_catalogRaw);
        final voiceKv = <String, String>{};
        final voiceSettings = VoiceSettings(
          catalog: catalog,
          readKv: (k) async => voiceKv[k],
          writeKv: (k, v) async => voiceKv[k] = v,
        );
        await voiceSettings.init();
        final voice = UnifiedVoiceService(
          settings: voiceSettings,
          catalog: catalog,
          offlinePackReady: () => false,
          backend: _NoopBackend(),
        );

        await tester.pumpWidget(_app(
          p,
          content,
          license: lic,
          tts: tts,
          voice: voice,
        ));
        await _pumpUntil(tester, find.byKey(const Key('autonomous_mode_card')));
        await tester.tap(find.byKey(const Key('autonomous_mode_switch')));
        await tester.pump(const Duration(milliseconds: 200));

        final h = find.text('Topic 7');
        await tester.ensureVisible(h);
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(h, warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(LevelScreen), findsNothing,
            reason: '自主入口不得绕过 license_state.allowsLevel');
        expect(find.textContaining('解锁码'), findsWidgets);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    });
  });
}
