/// 阶段4 G4：自主选择学习的门控边界（纯函数，无 I/O）。
///
/// 产品规则：
/// - 自主入口只绕**关卡进度门控**（前一关 80% 掌握那道门）；
/// - 不绕 `LicenseState.allowsLevel` 商业授权墙，G 起仍需权益；
/// - 自主进入不回写关卡进度：`completedLevels` 由 [shouldMarkLevelCompleted] 守门；
/// - 块级学习记录、复习排期照走既有数据模型，本文件不碰。
library;

import 'license_state.dart';

/// 是否允许进入某关。
///
/// [progressUnlocked] 来自 `isSceneUnlocked`（含 80% 前一关门）。
/// [autonomous] = 用户显式开启自主选择学习；为 true 时跳过进度门。
/// 商业授权永远先判，且不受自主模式影响。
bool canEnterContent({
  required bool progressUnlocked,
  required bool autonomous,
  required int levelIndex,
  LicenseState? license,
}) {
  return canEnterScene(
    progressUnlocked: progressUnlocked,
    licenseLocked: license != null && !license.allowsLevel(levelIndex),
    autonomous: autonomous,
  );
}

/// 页面侧便捷入口：已经有 `licenseLocked` 布尔时直接判定。
bool canEnterScene({
  required bool progressUnlocked,
  required bool licenseLocked,
  required bool autonomous,
}) =>
    !licenseLocked && (autonomous || progressUnlocked);

/// 自主完成时不得写 `completedLevels`，也不得据此调解锁相关 kv。
/// 关内的块级记录照常保存，下一次地图仍按既有算法动态算解锁。
bool shouldMarkLevelCompleted({required bool autonomous}) => !autonomous;
