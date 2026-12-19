/// 全局音色配置（S1-A）：单一持久化 key + 旧 key 只读迁移。
///
/// 存储复用现有 SQLite kv（`ProgressService.database`），不新增依赖。
/// 旧四个 key（`ttsVoice` / `ttsSpeed` / `hdVoiceEnabled` / `hdVoiceId`）
/// 在本包**只读不删**，作为迁移推断源；停写属 S5/F 包。
library;

import 'package:flutter/foundation.dart';

import 'voice_catalog.dart';
import 'voice_descriptor.dart';

/// 统一音色配置的持久化 key：全产品唯一。
const String kActiveVoiceIdKvKey = 'activeVoiceId';

/// 旧 key 的迁移日志事件名（只记配置维度，不记文本内容）。
const String kVoiceMigrationEvent = 'voice_config_migrated';

/// 从旧 kv 值推断语义 ID 的纯函数。
///
/// 规则（可审计）：
/// 1. 新 key `activeVoiceId` 若在目录中合法，直接使用（幂等）。
/// 2. 否则：`hdVoiceId` 非空 → 用户偏好高清/自然人声 → V1 语义位；
///    `ttsVoice` 非空（显式选过系统音色）→ 仍归到 V1 默认语义位，
///    因为 V1/V3 尚未绑定正式供应商，任何推断都不能把旧音色当成 V3。
/// 3. 一律默认 [VoiceCatalog.defaultVoiceId]。
///
/// 关键约束：**不把旧 Piper 音色名映射为 V1/V3 的供应商 Voice ID**，
/// 只推断「用户偏好语义位」，真实绑定须等 G1/G3 关闭后写入目录。
String resolveMigratedVoiceId(Map<String, String> legacyKv, VoiceCatalog catalog) {
  final newId = legacyKv[kActiveVoiceIdKvKey];
  if (newId != null && newId.isNotEmpty && catalog.contains(newId)) return newId;
  return catalog.defaultVoiceId;
}

/// 全局音色设置（ChangeNotifier，可注入 Provider）。
class VoiceSettings extends ChangeNotifier {
  VoiceSettings({
    required this.catalog,
    required Future<String?> Function(String key) readKv,
    required Future<void> Function(String key, String value) writeKv,
    Future<Map<String, String>> Function()? readAllKv,
    void Function(String event, Map<String, dynamic> params)? onEvent,
    bool devVoiceTestEnabled = false,
    Set<String> devVoiceTestIds = const <String>{},
  })  : _readKv = readKv,
        _writeKv = writeKv,
        _readAllKv = readAllKv,
        _onEvent = onEvent,
        _devVoiceTestEnabled = devVoiceTestEnabled,
        _devVoiceTestIds = devVoiceTestIds;

  final VoiceCatalog catalog;
  final Future<String?> Function(String key) _readKv;
  final Future<void> Function(String key, String value) _writeKv;
  final Future<Map<String, String>> Function()? _readAllKv;
  final void Function(String event, Map<String, dynamic> params)? _onEvent;

  /// dev 测试音色能力：默认 false。由装配层按 `AppEnvConfig.devVoiceTestEnabled`
  /// 显式注入；prod / 普通测试构造一律保持关闭，既有 fail-closed 断言逐字不变。
  final bool _devVoiceTestEnabled;
  final Set<String> _devVoiceTestIds;

  String _activeVoiceId = '';
  bool _initialized = false;

  /// 当前语义音色 ID（初始化前为空串）。
  String get activeVoiceId => _activeVoiceId;

  VoiceDescriptor? get activeVoice => catalog.byId(_activeVoiceId);

  bool get isInitialized => _initialized;

  /// 当前音色是否允许正式分发；G1/G3 未关闭时为 false。
  bool get activeIsProductionEligible => activeVoice?.isProductionEligible ?? false;

  /// 当前音色是否静默/降级候选：由目录授权状态决定，不由代码猜测。
  VoiceLicenseStatus get activeLicenseStatus =>
      activeVoice?.license.status ?? VoiceLicenseStatus.pending;

  /// 启动装配：读新 key；缺失时只读旧 key 做一次迁移并写回新 key。
  Future<void> init() async {
    if (_initialized) return;
    final stored = await _readKv(kActiveVoiceIdKvKey);
    if (stored != null && stored.isNotEmpty && catalog.contains(stored)) {
      _activeVoiceId = stored;
      _initialized = true;
      return;
    }

    final legacy = <String, String>{};
    if (_readAllKv != null) {
      try {
        legacy.addAll(await _readAllKv());
      } catch (_) {
        // 读旧配置失败不阻塞启动：按新装处理。
      }
    }
    final migrated = resolveMigratedVoiceId(legacy, catalog);
    _activeVoiceId = migrated;
    _initialized = true;

    // 迁移只写新 key；旧 key 原样保留，不清空、不删。
    try {
      await _writeKv(kActiveVoiceIdKvKey, migrated);
    } catch (_) {
      // 写失败时内存态仍生效，下次启动重复迁移（幂等）。
    }
    _emit(kVoiceMigrationEvent, {
      'from_new_key': stored ?? '',
      'legacy_ttsVoice': legacy['ttsVoice'] ?? '',
      'legacy_hdVoiceId': legacy['hdVoiceId'] ?? '',
      'legacy_hdVoiceEnabled': legacy['hdVoiceEnabled'] ?? '',
      'legacy_ttsSpeed': legacy['ttsSpeed'] ?? '',
      'to': migrated,
    });
  }

  /// 该语义位是否在「dev 开发测试音色能力」白名单内且能力已开启。
  ///
  /// 放宽的只有**授权与 status 两道检查**；资源就绪（bindings / 完整性 / 下载）
  /// 仍由 [readinessFor] 与统一服务的 `canSpeak` 兜底。不写正式授权记录。
  bool devTestVoiceAllowed(String id) =>
      _devVoiceTestEnabled && _devVoiceTestIds.contains(id);

  /// 该音色是否可被用户主动选择（配置层兜底，不依赖 UI 的 onTap 闸门）。
  bool canUserSelect(String id) {
    if (devTestVoiceAllowed(id)) return catalog.contains(id);
    return catalog.byId(id)?.isProductionEligible ?? false;
  }

  /// 目标音色不可选的显式原因；null 表示可选。
  String? selectionIssue(String id) {
    final v = catalog.byId(id);
    if (v == null) return '音色不在目录中';
    if (devTestVoiceAllowed(id)) return null;
    if (!v.license.isConfirmed) return '授权未确认，暂不可用';
    if (v.status != 'active') return '音色尚未启用';
    if (v.bindings.isEmpty) return '音色没有可用引擎绑定';
    return null;
  }

  /// 设置全局音色。未知 ID 不落库、不变更内存态。
  ///
  /// [requireEligible]=false 保持兼容语义（配置迁移/测试），只校验目录合法性；
  /// 用户主动切换路径（设置页）必须传 true，由配置层兜底授权资格，
  /// 不能只靠 UI 的 onTap 禁用，也不把 pending 音色伪装成已授权。
  Future<bool> setActiveVoiceId(
    String id, {
    bool requireEligible = false,
  }) async {
    final normalized = catalog.normalize(id);
    if (!catalog.contains(id) || normalized != id) return false;
    if (requireEligible && !canUserSelect(id)) return false;
    if (_activeVoiceId == id) return true;
    _activeVoiceId = id;
    try {
      await _writeKv(kActiveVoiceIdKvKey, id);
    } catch (_) {
      // 写失败保留内存态；下一帧仍按用户选择发声，本次不回滚。
    }
    _emit('voice_config_changed', {
      'id': id,
      'licenseStatus': activeLicenseStatus.name,
      'productionEligible': activeIsProductionEligible,
      'eligibilityChecked': requireEligible,
    });
    notifyListeners();
    return true;
  }

  /// 装配层兜底：把「当前生效音色」落到当前环境真正可用的音色上。
  ///
  /// 触发条件（缺一不动）：
  /// - 当前生效音色既不在 dev 测试白名单、也不可生产分发（典型场景：新装或从
  ///   旧版升级后，仍指向目录默认的 pending 语义位 V1/V3）；
  /// - 目录里确实存在「已确认授权」的正式音色。
  ///
  /// 动作：切到第一个可生产分发的正式音色并持久化；目录里没有正式音色时
  /// 什么都不做（保持 fail-closed，绝不把 pending 伪装成可用）。
  ///
  /// 返回本次切到的音色 ID；无需切换 / 无法切换返回 null。
  Future<String?> ensureUsableActiveVoice() async {
    final cur = activeVoice;
    if (cur != null && (devTestVoiceAllowed(cur.id) || cur.isProductionEligible)) {
      return null;
    }
    final prod = catalog.productionEligible;
    if (prod.isEmpty) return null;
    final target = prod.first.id;
    if (!await setActiveVoiceId(target, requireEligible: true)) return null;
    return target;
  }

  /// 当前音色不可用时的显式状态（不静默切到别的音色）。
  ///
  /// [resourceFailed] 由真实完整性校验提供；未接入校验时默认 false，
  /// 不得靠它把 pending 授权伪装成可用。
  VoiceReadiness readinessFor({
    required bool offlinePackReady,
    bool resourceFailed = false,
  }) {
    final v = activeVoice;
    if (v == null) return VoiceReadiness.unsupported;
    // dev 测试能力只跳过授权/status 两道；以下三道资源闸一律保留，
    // 保证「未下载 / 校验失败 / 无绑定」仍然有明确状态，不会伪装成可用。
    final devTest = devTestVoiceAllowed(v.id);
    if (!devTest) {
      if (!v.license.isConfirmed) return VoiceReadiness.unsupported;
      if (v.status != 'active') return VoiceReadiness.unsupported;
    }
    if (v.bindings.isEmpty) return VoiceReadiness.unsupported;
    if (resourceFailed) return VoiceReadiness.failed;
    return offlinePackReady ? VoiceReadiness.ready : VoiceReadiness.needsDownload;
  }

  void _emit(String event, Map<String, dynamic> params) {
    final cb = _onEvent;
    if (cb == null) return;
    try {
      cb(event, params);
    } catch (_) {}
  }
}
