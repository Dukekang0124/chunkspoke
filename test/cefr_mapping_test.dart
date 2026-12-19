// 阶段4 G1：统一等级映射服务专项测试。
//
// 钉死产品负责人确认的规则：
// - 底层五档 → 产品展示四级；B2 与 C1 同归 B2+；
// - B2+ 查询必须同时命中 B2 与 C1；
// - 空 / 非法 / 未知等级进「待整理」，不猜测不并档；
// - 文章、词块、课程（关卡）三类真实内容模型都走同一个映射入口；
// - 不改 ListeningLevel.label / baseRate，等级映射不碰播放速率。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/cefr_mapping.dart';

void main() {
  group('G1 原始五档 → 产品四级', () {
    test('A1 → A1', () {
      expect(productLevelFor('A1'), ProductLevel.a1);
      expect(classifyCefr('A1').level, ProductLevel.a1);
      expect(classifyCefr('A1').status, CefrClassifyStatus.classified);
    });

    test('A2 → A2', () {
      expect(productLevelFor('A2'), ProductLevel.a2);
      expect(classifyCefr('A2').level, ProductLevel.a2);
    });

    test('B1 → B1', () {
      expect(productLevelFor('B1'), ProductLevel.b1);
      expect(classifyCefr('B1').level, ProductLevel.b1);
    });

    test('B2 → B2+', () {
      expect(productLevelFor('B2'), ProductLevel.b2plus);
      expect(classifyCefr('B2').level, ProductLevel.b2plus);
    });

    test('C1 → B2+', () {
      expect(productLevelFor('C1'), ProductLevel.b2plus);
      expect(classifyCefr('C1').level, ProductLevel.b2plus);
    });

    test('B2+ 展示档 → 原始集合 {B2, C1}，双源缺一不可', () {
      expect(rawKeysFor(ProductLevel.b2plus), unorderedEquals(['B2', 'C1']));
      expect(rawKeysFor(ProductLevel.b2plus).length, 2);
      expect(matchesProductLevel('B2', ProductLevel.b2plus), isTrue);
      expect(matchesProductLevel('C1', ProductLevel.b2plus), isTrue);
      // 低等级不得冒充 B2+。
      expect(matchesProductLevel('B1', ProductLevel.b2plus), isFalse);
      expect(matchesProductLevel('A2', ProductLevel.b2plus), isFalse);
    });

    test('其余展示档只映射各自原始档', () {
      expect(rawKeysFor(ProductLevel.a1), unorderedEquals(['A1']));
      expect(rawKeysFor(ProductLevel.a2), unorderedEquals(['A2']));
      expect(rawKeysFor(ProductLevel.b1), unorderedEquals(['B1']));
      expect(matchesProductLevel('C1', ProductLevel.a1), isFalse);
      expect(matchesProductLevel('B2', ProductLevel.b1), isFalse);
    });
  });

  group('G1 展示名称与四级固定', () {
    test('四个展示名称严格按产品规则', () {
      expect(productLabel(ProductLevel.a1), 'A1 入门');
      expect(productLabel(ProductLevel.a2), 'A2 初级');
      expect(productLabel(ProductLevel.b1), 'B1 中级');
      expect(productLabel(ProductLevel.b2plus), 'B2+ 进阶');
    });

    test('产品展示档固定为四级，不含待整理作为第五档', () {
      expect(productLevels, [
        ProductLevel.a1,
        ProductLevel.a2,
        ProductLevel.b1,
        ProductLevel.b2plus,
      ]);
      expect(productLevels.length, 4);
      expect(rawCefrKeys, ['A1', 'A2', 'B1', 'B2', 'C1']);
    });
  });

  group('G1 空 / 非法 / 未知等级 → 待整理', () {
    test('空串与 null 不猜测等级', () {
      for (final raw in [null, '', '   ']) {
        final r = classifyCefr(raw);
        expect(r.level, isNull);
        expect(r.status, CefrClassifyStatus.unclassified);
        expect(r.isUnclassified, isTrue);
        expect(r.displayLabel, kUnclassifiedLabel);
      }
    });

    test('非法与未知等级进待整理，不并入任何展示档', () {
      for (final raw in ['A3', 'B2+', 'C2', 'english', '?', 'Z9']) {
        final r = classifyCefr(raw);
        expect(r.level, isNull, reason: '$raw 不得被推断为任何展示档');
        expect(r.status, CefrClassifyStatus.unclassified);
        expect(isKnownRawCefr(raw), isFalse);
        for (final p in productLevels) {
          expect(matchesProductLevel(raw, p), isFalse);
        }
      }
    });

    test('归一容错：首尾空白与大小写不影响合法五档', () {
      expect(classifyCefr('  b2 ').level, ProductLevel.b2plus);
      expect(classifyCefr('c1').level, ProductLevel.b2plus);
      expect(classifyCefr('\ta1\n').level, ProductLevel.a1);
      expect(classifyCefr(' B1 ').raw, 'B1');
      expect(isKnownRawCefr('c1'), isTrue);
    });
  });

  group('G1 三类真实内容同源映射', () {
    test('文章 / 词块 / 课程（关卡）都走 classifyCefr，B2 与 C1 同归 B2+', () {
      // 课程（关卡）
      Level level(String cefr) => Level(
            id: 'L-$cefr',
            theme: 'test',
            sceneImage: '',
            chunks: const [],
            cefr: cefr,
          );
      // 词块
      Chunk chunk(String cefr) => Chunk(
            id: 'C-$cefr',
            text: 'hello',
            semantic: 'hello',
            meaningCN: '你好',
            sentence: ChunkSentence(
              text: 'hello',
              slots: [],
              coreWords: [],
              swapSlotIndex: -1,
              swapOptions: [],
            ),
            cefr: cefr,
          );
      // 文章
      ListeningArticle article(String raw) => ListeningArticle(
            id: 'A-$raw',
            title: 'test',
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

      for (final raw in ['B2', 'C1']) {
        expect(classifyCefr(level(raw).cefr).level, ProductLevel.b2plus);
        expect(classifyCefr(chunk(raw).cefr).level, ProductLevel.b2plus);
        expect(
            classifyCefr(article(raw).level.key).level, ProductLevel.b2plus);
      }
      // 低等级不会被任何内容类型冒充成 B2+。
      expect(classifyCefr(level('B1').cefr).level, ProductLevel.b1);
      expect(classifyCefr(chunk('A2').cefr).level, ProductLevel.a2);
      expect(classifyCefr(article('A1').level.key).level, ProductLevel.a1);
      // 原始字段没有被映射服务改写。
      expect(level('C1').cefr, 'C1');
      expect(chunk('B2').cefr, 'B2');
      expect(article('B2').levelRaw, 'B2');
    });
  });

  group('G1 播放逻辑保护', () {
    test('不修改 ListeningLevel.label / baseRate，映射服务不耦合播放枚举', () {
      final src = File('lib/models/listening_article.dart').readAsStringSync();
      expect(src.contains("a1('A1', 'A1 入门', 0.75"), isTrue);
      expect(src.contains("a2('A2', 'A2 基础', 0.75"), isTrue);
      expect(src.contains("b1('B1', 'B1 进阶', 1.00"), isTrue);
      expect(src.contains("b2('B2', 'B2 流利', 1.00"), isTrue);
      expect(src.contains("c1('C1', 'C1 自主', 1.25"), isTrue);

      // 只看真实代码，文档注释里声明「不得触碰」边界是允许的。
      final mapping = File('lib/services/cefr_mapping.dart')
          .readAsStringSync()
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('///') &&
              !line.trimLeft().startsWith('//'))
          .join('\n');
      expect(mapping.contains('ListeningLevel'), isFalse,
          reason: '等级映射不得引用播放速率枚举');
      expect(mapping.contains('baseRate'), isFalse);
      expect(mapping.contains('setSpeechRate'), isFalse);
    });
  });
}
