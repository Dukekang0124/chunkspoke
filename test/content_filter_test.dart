// 阶段4 G3：统一内容筛选口径专项测试。
//
// 钉死产品规则：
// - 四级筛选，B2+ 同时命中 B2 与 C1；
// - 类型/状态/等级三条件可组合，数量随组合重算；
// - 只展示真实存在的类型与状态；空分类如实显示 0；
// - 待整理内容不并入任何展示档；
// - 真实资产统计数量与阶段1只读实测一致，不虚构、不借档。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/cefr_mapping.dart';
import 'package:chunkspoke_flutter/services/chunk_asset.dart';
import 'package:chunkspoke_flutter/services/content_filter.dart';

List<ContentEntry> _sample() => [
      const ContentEntry(id: 'a1', kind: ContentKind.article, rawLevel: 'A1'),
      const ContentEntry(id: 'a2', kind: ContentKind.article, rawLevel: 'A2'),
      const ContentEntry(id: 'b1', kind: ContentKind.article, rawLevel: 'B1'),
      const ContentEntry(id: 'b2', kind: ContentKind.article, rawLevel: 'B2'),
      const ContentEntry(id: 'c1', kind: ContentKind.article, rawLevel: 'C1'),
      const ContentEntry(id: 'c1b', kind: ContentKind.article, rawLevel: ' C1 '),
      const ContentEntry(id: 'x', kind: ContentKind.article, rawLevel: ''),
      const ContentEntry(
          id: 'kb1',
          kind: ContentKind.chunk,
          rawLevel: 'B1',
          assetState: ChunkAssetState.learning),
      const ContentEntry(
          id: 'kc1',
          kind: ContentKind.chunk,
          rawLevel: 'C1',
          assetState: ChunkAssetState.mastered),
      const ContentEntry(
          id: 'lb2',
          kind: ContentKind.course,
          rawLevel: 'B2',
          assetState: ChunkAssetState.relearning),
    ];

void main() {
  group('G3 四级筛选与 B2+ 双源', () {
    test('四级数量从真实条目计算，B2+ 含 B2 与 C1', () {
      final counts = buildContentCounts(_sample(), const ContentFilter());
      expect(counts.total, 10);
      expect(counts.countFor(ProductLevel.a1), 1);
      expect(counts.countFor(ProductLevel.a2), 1);
      expect(counts.countFor(ProductLevel.b1), 2, reason: '文章 B1 + 词块 B1');
      expect(counts.countFor(ProductLevel.b2plus), 5,
          reason: '文章 B2×1 + 文章 C1×2 + 词块 C1×1 + 关卡 B2×1');
    });

    test('B2+ 筛选实际返回 B2/C1，不返回 B1', () {
      final b2plus = _sample()
          .where((e) => const ContentFilter(level: ProductLevel.b2plus).matches(e))
          .map((e) => e.id)
          .toSet();
      expect(b2plus, {'b2', 'c1', 'c1b', 'kc1', 'lb2'});
      expect(b2plus.contains('b1'), isFalse);
      expect(b2plus.contains('x'), isFalse);
    });

    test('待整理不进任何档，但数量独立可见', () {
      final counts = buildContentCounts(_sample(), const ContentFilter());
      expect(counts.unclassified, 1);
      for (final lv in productLevels) {
        expect(counts.countFor(lv) + counts.unclassified, lessThanOrEqualTo(10));
      }
    });
  });

  group('G3 三条件组合', () {
    test('等级 + 类型 + 状态同时生效', () {
      const filter = ContentFilter(
        level: ProductLevel.b2plus,
        kind: ContentKind.chunk,
        assetState: ChunkAssetState.mastered,
      );
      final hits = _sample().where(filter.matches).map((e) => e.id).toList();
      expect(hits, ['kc1']);
      final counts = buildContentCounts(_sample(), filter);
      expect(counts.total, 1);
      // 组合筛选下，其它档/类型/状态如实显示 0，不借档补数。
      expect(counts.countFor(ProductLevel.a1), 0);
      expect(counts.countKind(ContentKind.course), 0);
      expect(counts.countState(ChunkAssetState.learning), 0);
    });

    test('只统计真实存在的类型与状态，空分类不造 chip', () {
      final counts = buildContentCounts(_sample(), const ContentFilter());
      expect(counts.byKind.keys,
          unorderedEquals(ContentKind.values)); // 样例三类都存在
      expect(counts.byState.keys,
          unorderedEquals([ChunkAssetState.learning, ChunkAssetState.mastered, ChunkAssetState.relearning]));
      expect(counts.countState(ChunkAssetState.consolidated), 0);
      // 只有文章时，词块/关卡不出现在 byKind。
      final articlesOnly = buildContentCounts(
        _sample().where((e) => e.kind == ContentKind.article),
        const ContentFilter(),
      );
      expect(articlesOnly.byKind.keys, [ContentKind.article]);
      expect(articlesOnly.byKind.containsKey(ContentKind.chunk), isFalse);
    });

    test('状态语义：只有词块有 ChunkAssetState，文章/关卡不被误映射', () {
      // 真实模型核对：ListeningArticle / Level / Chunk 三类模型本身都没有状态字段；
      // 状态只来自词块进度行 ChunkRow.assetState，因此文章/关卡的 assetState 为 null。
      const entries = [
        ContentEntry(id: 'art_b2', kind: ContentKind.article, rawLevel: 'B2'),
        ContentEntry(id: 'course_b2', kind: ContentKind.course, rawLevel: 'B2'),
        ContentEntry(
            id: 'chunk_b2',
            kind: ContentKind.chunk,
            rawLevel: 'B2',
            assetState: ChunkAssetState.mastered),
        ContentEntry(id: 'chunk_unknown', kind: ContentKind.chunk, rawLevel: ''),
      ];
      const stateFilter = ContentFilter(assetState: ChunkAssetState.mastered);
      final hit = entries.where(stateFilter.matches).toList();
      expect(hit, hasLength(1));
      expect(hit.single.id, 'chunk_b2',
          reason: '状态筛选只能命中真实带状态的词块');
      expect(hit.single.kind, ContentKind.chunk);

      final counts = buildContentCounts(entries, stateFilter);
      expect(counts.byState.keys, [ChunkAssetState.mastered],
          reason: '不为空状态造第五种状态');
      expect(counts.countKind(ContentKind.article), 0);
      expect(counts.countKind(ContentKind.course), 0);
      expect(counts.byLevel[ProductLevel.b2plus], 1,
          reason: '组合口径一致：B2+ 下只有 1 条带已掌握状态的内容');
      // 无状态条目（含空等级待整理）不因筛选而被当成任何学习状态。
      expect(entries.first.assetState, isNull);
      expect(entries.last.assetState, isNull);
      expect(ChunkAssetState.values.length, 6);
    });

    test('copyWith 可清维度，不产生隐式残留条件', () {
      const f = ContentFilter(
          level: ProductLevel.a1,
          kind: ContentKind.article,
          assetState: ChunkAssetState.learning);
      expect(f.copyWith(clearLevel: true).level, isNull);
      expect(f.copyWith(clearLevel: true).kind, ContentKind.article);
      expect(f.copyWith(clearKind: true).kind, isNull);
      expect(f.copyWith(clearAssetState: true).assetState, isNull);
      expect(f.copyWith(level: ProductLevel.b1).level, ProductLevel.b1);
    });
  });

  group('G3 真实资产数量', () {
    test('文章 / 词块 / 关卡数量来自 assets，B2+ 不虚报', () {
      final rawArticles =
          File('assets/listening_articles.json').readAsStringSync();
      final rawPack = File('assets/content_pack.json').readAsStringSync();
      final articles = ListeningPack.fromJson(
          jsonDecode(rawArticles) as Map<String, dynamic>);
      final pack =
          ContentPack.fromJson(jsonDecode(rawPack) as Map<String, dynamic>);
      final allChunks = pack.levels.expand((l) => l.chunks).toList();

      final entries = <ContentEntry>[
        for (final a in articles.articles)
          ContentEntry(id: a.id, kind: ContentKind.article, rawLevel: a.levelRaw),
        for (final c in allChunks)
          ContentEntry(id: c.id, kind: ContentKind.chunk, rawLevel: c.cefr),
        for (final l in pack.levels)
          ContentEntry(id: l.id, kind: ContentKind.course, rawLevel: l.cefr),
      ];

      final empty = buildContentCounts(entries, const ContentFilter());
      // 阶段1只读实测：文章 33（A1=14/A2=2/B1=14/B2=1/C1=2）、词块 517、
      // 关卡 21。这里不硬编码总数，只钉死 B2+ 的真实来源与空档为 0。
      final articlesB2 = articles.articles
          .where((a) => a.levelRaw.trim().toUpperCase() == 'B2')
          .length;
      final articlesC1 = articles.articles
          .where((a) => a.levelRaw.trim().toUpperCase() == 'C1')
          .length;
      final b2plusArticles = buildContentCounts(
        entries,
        const ContentFilter(
            level: ProductLevel.b2plus, kind: ContentKind.article),
      ).total;
      expect(b2plusArticles, articlesB2 + articlesC1,
          reason: 'B2+ 文章必须同时统计 B2 与 C1');

      final chunksB2 = allChunks.where((c) => c.cefr == 'B2').length;
      final chunksC1 = allChunks.where((c) => c.cefr == 'C1').length;
      final b2plusChunks = buildContentCounts(
        entries,
        const ContentFilter(level: ProductLevel.b2plus, kind: ContentKind.chunk),
      ).total;
      expect(b2plusChunks, chunksB2 + chunksC1);

      final b2plusCourses = buildContentCounts(
        entries,
        const ContentFilter(level: ProductLevel.b2plus, kind: ContentKind.course),
      ).total;
      expect(b2plusCourses,
          pack.levels.where((l) => ['B2', 'C1'].contains(l.cefr)).length);

      // 四级固定；待整理不与四级相加凑总数之外的口径。
      expect(empty.byLevel.length, 4);
      expect(empty.total, entries.length);
      final classified = productLevels.fold<int>(
          0, (sum, lv) => sum + empty.countFor(lv));
      expect(classified + empty.unclassified, entries.length);
    });
  });
}
