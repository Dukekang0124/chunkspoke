/// 阶段4 G1：统一 CEFR 等级映射服务。
///
/// 设计边界（产品负责人已确认规则，不得自行改变）：
/// - 底层五档 `A1/A2/B1/B2/C1` 是**内容原始等级**，是真相源，本服务只读不改；
/// - 产品展示四级 `A1/A2/B1/B2+` 全部由本服务**派生**，任何页面不得自行写转换逻辑；
/// - `B2+` 同时匹配原始 `B2` 与 `C1`；
/// - 空 / 非法 / 未知等级进入「待整理」，不猜测、不并入任何展示档；
/// - 本服务只管内容分类与展示，**不负责播放速度**。
///   `ListeningLevel.label` / `baseRate` 属播放速率梯与内容校验语义，禁止在本文件触碰。
library;

/// 产品展示四级。与底层五档不同构：B2 与 C1 同归 [b2plus]。
enum ProductLevel { a1, a2, b1, b2plus }

/// 映射结果状态。未分类不是第四级以外的第五档，只是「待整理」。
enum CefrClassifyStatus { classified, unclassified }

/// 一次等级归一的结果。[raw] 为归一后的原始字面量，供诊断与空状态展示。
class CefrClassification {
  const CefrClassification({
    required this.raw,
    required this.status,
    this.level,
  });

  final String raw;
  final CefrClassifyStatus status;
  final ProductLevel? level;

  bool get isClassified => level != null;
  bool get isUnclassified => level == null;

  /// 展示名称。待整理不冒充任何产品展示档。
  String get displayLabel =>
      level == null ? kUnclassifiedLabel : productLabel(level!);
}

/// 待整理状态的唯一展示文案。
const String kUnclassifiedLabel = '待整理';

/// 产品展示四级，顺序固定：全部之外的四个筛选档。
const List<ProductLevel> productLevels = [
  ProductLevel.a1,
  ProductLevel.a2,
  ProductLevel.b1,
  ProductLevel.b2plus,
];

/// 底层五档原始键（与 `content_pack.dart:kCefrKeys` 同口径）。
const List<String> rawCefrKeys = ['A1', 'A2', 'B1', 'B2', 'C1'];

/// 原始等级字面量归一：去首尾空白、转大写。
/// 空值归一为空串，交由 [classifyCefr] 判为待整理。
String normalizeCefrKey(String? raw) => raw?.trim().toUpperCase() ?? '';

/// 产品展示档的稳定存储键。与 [ProductLevel.name] 同值，独立函数避免 UI/持久化层
/// 各自拼字符串；脏值一律回落 null，由调用方决定是否使用默认偏好。
ProductLevel? productLevelFromKey(String? key) {
  switch (key?.trim().toLowerCase()) {
    case 'a1':
      return ProductLevel.a1;
    case 'a2':
      return ProductLevel.a2;
    case 'b1':
      return ProductLevel.b1;
    case 'b2plus':
      return ProductLevel.b2plus;
    default:
      return null;
  }
}

/// 产品展示档 → 稳定存储键。
String productLevelKey(ProductLevel level) => level.name;

/// 原始等级 → 产品展示等级。未知/空返回 null（不得推断）。
ProductLevel? productLevelFor(String? raw) {
  switch (normalizeCefrKey(raw)) {
    case 'A1':
      return ProductLevel.a1;
    case 'A2':
      return ProductLevel.a2;
    case 'B1':
      return ProductLevel.b1;
    case 'B2':
    case 'C1':
      return ProductLevel.b2plus;
    default:
      return null;
  }
}

/// 展示等级 → 原始等级集合。B2+ 必须同时含 B2 与 C1。
Set<String> rawKeysFor(ProductLevel level) {
  switch (level) {
    case ProductLevel.a1:
      return const {'A1'};
    case ProductLevel.a2:
      return const {'A2'};
    case ProductLevel.b1:
      return const {'B1'};
    case ProductLevel.b2plus:
      return const {'B2', 'C1'};
  }
}

/// 展示等级名称，严格使用产品负责人确认的四个标签。
String productLabel(ProductLevel level) {
  switch (level) {
    case ProductLevel.a1:
      return 'A1 入门';
    case ProductLevel.a2:
      return 'A2 初级';
    case ProductLevel.b1:
      return 'B1 中级';
    case ProductLevel.b2plus:
      return 'B2+ 进阶';
  }
}

/// 原始等级是否有效（属于底层五档之一）。
bool isKnownRawCefr(String? raw) => productLevelFor(raw) != null;

/// 原始等级是否属于某个产品展示档。B2+ 查询用本函数，天然双源。
bool matchesProductLevel(String? raw, ProductLevel level) =>
    rawKeysFor(level).contains(normalizeCefrKey(raw));

/// 统一归一入口：文章、词块、课程（关卡）等所有内容类型都必须走这里。
CefrClassification classifyCefr(String? raw) {
  final normalized = normalizeCefrKey(raw);
  final level = productLevelFor(normalized);
  return CefrClassification(
    raw: normalized,
    status: level == null
        ? CefrClassifyStatus.unclassified
        : CefrClassifyStatus.classified,
    level: level,
  );
}
