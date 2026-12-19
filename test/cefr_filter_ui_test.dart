// 阶段4 G3：四级筛选在真实页面上的行为测试。
//
// 服务层口径见 content_filter_test.dart；这里验证 UI 真正使用 G1/G3：
// - 词块库四级 chips 数量来自真实数据，B2+ 同时筛到 B2/C1；
// - 状态筛选与等级可组合；待整理内容不进任何档；
// - 磨耳朵首页四级筛选 B2+ 能查到 B2 与 C1 文章；
// - G2 用户水平只做首次预选。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/screens/library.dart';
import 'package:chunkspoke_flutter/screens/listening_home_screen.dart';
import 'package:chunkspoke_flutter/services/chunk_asset.dart';
import 'package:chunkspoke_flutter/services/cefr_mapping.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/state_machine.dart';

Chunk _chunk(String id, String cefr) => Chunk(
      id: id,
      text: id,
      semantic: 'content',
      meaningCN: '',
      cefr: cefr,
      sentence: ChunkSentence(
        text: id,
        slots: const [],
        coreWords: const [],
        swapSlotIndex: -1,
        swapOptions: const [],
      ),
    );

ListeningArticle _article(String raw) => ListeningArticle(
      id: 'art_$raw',
      title: '标题_$raw',
      scene: 'test',
      sceneLabel: '测试',
      summaryCN: '',
      updatedAt: '2026-12-17',
      audioUrl: '',
      collectLimit: 8,
      levelRaw: raw,
      level: ListeningLevel.parse(raw) ?? ListeningLevel.b1,
      sentences: const [],
    );

Future<ProgressService> _progress(Directory dir) async {
  final p = ProgressService(db: AppDatabase(path: '${dir.path}/p.db'));
  await p.init();
  return p;
}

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

  testWidgets('词块库：四级数量真实，B2+ 双源，状态与等级可组合', (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('g3_library_ui');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    await tester.runAsync(() async {
      final p = await _progress(dir);
      for (final id in ['a1', 'a2', 'b2', 'c1', 'unknown']) {
        await p.database.upsertChunk(ChunkRow(
          chunkKey: id,
          level: ChunkLevel.l4,
          dueDate: DateTime.now().millisecondsSinceEpoch + 86400000,
          failCount: 0,
          lastScore: 90,
          reviewStage: 1,
          assetState: id == 'b2'
              ? ChunkAssetState.mastered
              : ChunkAssetState.consolidating,
        ));
      }
      final content = ContentPack(version: 'test', levels: [
        Level(
          id: 'L1',
          theme: 'test',
          sceneImage: '',
          chunks: [
            _chunk('a1', 'A1'),
            _chunk('a2', 'A2'),
            _chunk('b2', 'B2'),
            _chunk('c1', 'C1'),
            _chunk('unknown', ''),
          ],
        ),
      ]);
      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ProgressService>.value(value: p),
          Provider<ContentPack>.value(value: content),
          Provider<ListeningPack>.value(value: ListeningPack(
              version: 1, generatedAt: '', articles: const [])),
        ],
        child: const MaterialApp(home: Scaffold(body: LibraryScreen())),
      ));
      await _pumpUntil(tester, find.text('b2'));

      // 四级固定；B2+ 数量 = B2 + C1 = 2；待整理不进任何档。
      for (final lv in productLevels) {
        expect(find.byKey(Key('library_filter_cefr_${lv.name}')), findsOneWidget);
      }
      expect(find.text('B2+ 进阶 2'), findsOneWidget);
      expect(find.text('A1 入门 1'), findsOneWidget);
      // 点 B2+：只见 B2/C1，低等级与待整理消失。
      await tester.tap(find.byKey(const Key('library_filter_cefr_b2plus')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('b2'), findsOneWidget);
      expect(find.text('c1'), findsOneWidget);
      expect(find.text('a1'), findsNothing);
      expect(find.text('a2'), findsNothing);
      expect(find.text('unknown'), findsNothing);

      // 再叠状态「已掌握」：只剩 B2（真实 ChunkAssetState，无新造状态）。
      await tester.tap(find.byKey(const Key('library_filter_state_mastered')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('b2'), findsOneWidget);
      expect(find.text('c1'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  testWidgets('磨耳朵首页：B2+ 同时查到 B2 与 C1 文章，用户水平只做预选',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('g3_listening_ui');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    await tester.runAsync(() async {
      final p = await _progress(dir);
      final pack = ListeningPack(version: 1, generatedAt: '', articles: [
        _article('A1'),
        _article('A2'),
        _article('B1'),
        _article('B2'),
        _article('C1'),
      ]);
      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ProgressService>.value(value: p),
          Provider<ListeningPack>.value(value: pack),
        ],
        child: const MaterialApp(home: Scaffold(body: ListeningHomeScreen())),
      ));
      await _pumpUntil(tester, find.byKey(const Key('listening_tile_art_B2')));

      expect(
          find.byKey(const Key('listening_cefr_chip_b2plus')), findsOneWidget);
      expect(find.text('B2+ 进阶 2'), findsOneWidget);
      await tester.tap(find.byKey(const Key('listening_cefr_chip_b2plus')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('listening_tile_art_B2')), findsWidgets);
      expect(find.byKey(const Key('listening_tile_art_C1')), findsWidgets);
      expect(find.byKey(const Key('listening_tile_art_B1')), findsNothing);
      expect(find.byKey(const Key('listening_tile_art_A1')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  testWidgets('磨耳朵首页：G2 用户水平 A1 只做首次预选，不限制手动切换',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('g3_listening_pref');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    await tester.runAsync(() async {
      final p = await _progress(dir);
      await p.setUserCefr(ProductLevel.a1);
      final pack = ListeningPack(version: 1, generatedAt: '', articles: [
        _article('A1'),
        _article('C1'),
      ]);
      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ProgressService>.value(value: p),
          Provider<ListeningPack>.value(value: pack),
        ],
        child: const MaterialApp(home: Scaffold(body: ListeningHomeScreen())),
      ));
      await _pumpUntil(tester, find.byKey(const Key('listening_tile_art_A1')));
      expect(find.byKey(const Key('listening_tile_art_C1')), findsNothing);

      // 用户手动切到 B2+，不受偏好限制（偏好不是访问白名单）。
      await tester.tap(find.byKey(const Key('listening_cefr_chip_b2plus')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('listening_tile_art_C1')), findsWidgets);
      expect(find.byKey(const Key('listening_tile_art_A1')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
