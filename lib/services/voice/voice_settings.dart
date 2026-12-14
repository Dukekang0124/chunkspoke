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
  })  : _readKv = readKv,
        _writeKv = writeKv,
        _readAllKv = readAllKv,
        _onEvent = onEvent;

  final VoiceCatalog catalog;
  final Future<String?> Function(String key) _readKv;
  final Future<void> Function(String key, String value) _writeKv;
  final Future<Map<String, String>> Function()? _readAllKv;
  final void Function(String event, Map<String, dynamic> params)? _onEvent;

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

  /// 设置全局音色。未知 ID 不落库、不变更内存态。
  Future<bool> setActiveVoiceId(String id) async {
    final normalized = catalog.normalize(id);
    if (!catalog.contains(id) || normalized != id) return false;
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
    });
    notifyListeners();
    return true;
  }

  /// 当前音色不可用时的显式状态（不静默切到别的音色）。
  VoiceReadiness readinessFor({required bool offlinePackReady}) {
    final v = activeVoice;
    if (v == null) return VoiceReadiness.unsupported;
    if (!v.license.isConfirmed) return VoiceReadiness.unsupported;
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
