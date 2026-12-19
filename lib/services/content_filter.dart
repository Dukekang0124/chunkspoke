/// 阶段4 G3：统一内容筛选口径（四级等级 + 内容类型 + 学习状态）。
///
/// 规则来源：产品负责人确认的阶段4规则，不得自行改变：
/// - 等级只用 G1 的四个产品展示档；B2+ 天然包含 B2 与 C1；
/// - 内容类型只列真实存在的三类（文章 / 词块 / 关卡）；
/// - 学习状态只认 [ChunkAssetState] 六种真实状态，不造第五、第七种；
/// - 数量一律从传入的真实条目计算；空分类就是 0，不虚构、不借档。
///
/// 本文件是纯计算，不读 kv、不读平台通道，便于单测与 UI 复用。
library;

import 'cefr_mapping.dart';
import 'chunk_asset.dart';

/// 三类真实内容。UI 只展示统计里数量 > 0 的类型。
enum ContentKind { article, chunk, course }

extension ContentKindLabel on ContentKind {
  String get label {
    switch (this) {
      case ContentKind.article:
        return '文章';
      case ContentKind.chunk:
        return '词块';
      case ContentKind.course:
        return '关卡';
    }
  }
}

/// 一条可筛选内容。rawLevel 保留原始等级，映射只读派生。
class ContentEntry {
  const ContentEntry({
    required this.id,
    required this.kind,
    required this.rawLevel,
    this.assetState,
  });

  final String id;
  final ContentKind kind;
  final String rawLevel;
  final ChunkAssetState? assetState;

  ProductLevel? get level => productLevelFor(rawLevel);
}

/// 三个维度可同时生效的筛选条件。null = 该维度不限制。
class ContentFilter {
  const ContentFilter({this.level, this.kind, this.assetState});

  final ProductLevel? level;
  final ContentKind? kind;
  final ChunkAssetState? assetState;

  ContentFilter copyWith({
    ProductLevel? level,
    bool clearLevel = false,
    ContentKind? kind,
    bool clearKind = false,
    ChunkAssetState? assetState,
    bool clearAssetState = false,
  }) {
    return ContentFilter(
      level: clearLevel ? null : (level ?? this.level),
      kind: clearKind ? null : (kind ?? this.kind),
      assetState: clearAssetState ? null : (assetState ?? this.assetState),
    );
  }

  bool matches(ContentEntry entry) {
    if (level != null && !matchesProductLevel(entry.rawLevel, level!)) {
      return false;
    }
    if (kind != null && entry.kind != kind) return false;
    if (assetState != null && entry.assetState != assetState) return false;
    return true;
  }
}

/// 当前筛选条件下的真实数量。byLevel 固定四级（空档显示 0），
/// byKind / byState 只含数量 > 0 的真实类型与状态。
class ContentCounts {
  const ContentCounts({
    required this.total,
    required this.byLevel,
    required this.unclassified,
    required this.byKind,
    required this.byState,
  });

  final int total;
  final Map<ProductLevel, int> byLevel;
  final int unclassified;
  final Map<ContentKind, int> byKind;
  final Map<ChunkAssetState, int> byState;

  int countFor(ProductLevel level) => byLevel[level] ?? 0;
  int countKind(ContentKind kind) => byKind[kind] ?? 0;
  int countState(ChunkAssetState state) => byState[state] ?? 0;
}

/// 在 [filter] 的其它维度固定时计算各维度数量，保证筛选与数量口径一致。
ContentCounts buildContentCounts(
  Iterable<ContentEntry> entries,
  ContentFilter filter,
) {
  final all = entries.toList(growable: false);
  int count(ContentFilter f, bool Function(ContentEntry e) extra) =>
      all.where((e) => f.matches(e) && extra(e)).length;

  // 四级固定，空档也保留 0；逐档用 copyWith 重算，和类型/状态条件保持组合。
  final byLevel = <ProductLevel, int>{
    for (final lv in productLevels)
      lv: count(filter.copyWith(level: lv), (_) => true),
  };

  final noLevel = filter.copyWith(clearLevel: true);
  final unclassified = count(noLevel, (e) => e.level == null);

  final byKind = <ContentKind, int>{};
  for (final kind in ContentKind.values) {
    final n = count(filter.copyWith(kind: kind), (_) => true);
    if (n > 0) byKind[kind] = n;
  }

  final byState = <ChunkAssetState, int>{};
  for (final state in ChunkAssetState.values) {
    final n = count(filter.copyWith(assetState: state), (_) => true);
    if (n > 0) byState[state] = n;
  }

  return ContentCounts(
    total: count(filter, (_) => true),
    byLevel: byLevel,
    unclassified: unclassified,
    byKind: byKind,
    byState: byState,
  );
}
