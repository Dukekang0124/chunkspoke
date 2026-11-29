import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/services/license_code.dart';

/// P2-1（审计 2026-11-16）· 免费区判据的**身份锚**。
///
/// `LicenseState.allowsLevel(index)` 的判据是下标，所以「前 7 关」是否等于
/// 对外口径的 S0+A–F，完全取决于 `assets/content_pack.json` 的关卡顺序。
/// 这里把身份和块数按 id 钉死：谁在前面插一关，这个测试先红。

const List<String> _expectedFreeIds = ['S0', 'A', 'B', 'C', 'D', 'E', 'F'];
const int _expectedFreeChunks = 167;
const int _expectedTotalChunks = 517;
const int _expectedLevelCount = 21;

Map<String, dynamic> _pack() =>
    jsonDecode(File('assets/content_pack.json').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _levels(Map<String, dynamic> pack) => [
      for (final raw in pack['levels'] as List)
        Map<String, dynamic>.from(raw as Map),
    ];

List<String> _ids(List<Map<String, dynamic>> levels) =>
    [for (final l in levels) l['id'].toString()];

int _chunks(Map<String, dynamic> level) => (level['chunks'] as List).length;

int _sum(List<Map<String, dynamic>> levels) =>
    levels.fold(0, (n, l) => n + _chunks(l));

void main() {
  test('免费区身份 = S0+A–F（7 关 167 块），全量 21 关 517 块', () {
    final levels = _levels(_pack());
    expect(levels.length, _expectedLevelCount);

    final free = levels.take(kFreeLevelCount).toList();
    expect(_ids(free), _expectedFreeIds,
        reason: '免费区是「哪 7 关」而不是「前 7 个下标」；顺序一变口径就错');
    expect(_sum(free), _expectedFreeChunks);
    expect(_sum(levels), _expectedTotalChunks);
  });

  test('在最前面插一关，旧的「前 7 下标」口径会当场变（闸有牙）', () {
    final levels = _levels(_pack());
    final inserted = [
      <String, dynamic>{
        'id': 'PRE',
        'theme': 'warm-up',
        'chunks': <dynamic>[],
      },
      ...levels,
    ];
    final freeAfter = _ids(inserted.take(kFreeLevelCount).toList());
    expect(freeAfter, isNot(_expectedFreeIds),
        reason: '插入后免费 7 关变成 PRE+S0+A–F：这正是 P2-1 要防的静默失准');
    expect(freeAfter.first, 'PRE');
    expect(freeAfter.contains('F'), isFalse);
  });
}
