/// 统一音色目录（S1-A）：从 assets/voice_catalog.json 加载并校验。
///
/// 闸门职责：
/// - 语义 ID 是唯一可被持久化的音色标识；
/// - 供应商 Voice ID / 模型 ID 只允许来自目录文件，代码不硬编码；
/// - `license.status != confirmed` 的音色不得进入正式分发（[productionEligible]）。
library;

import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../app_env.dart';
import 'voice_descriptor.dart';

/// 目录文件默认路径（加入 pubspec assets 白名单）。
const String kVoiceCatalogAsset = 'assets/voice_catalog.json';

/// 新装默认语义 ID。
const String kDefaultVoiceId = 'v1_default';

/// 可选男声语义 ID。
const String kV3VoiceId = 'v3_male';

/// 解析目录的纯函数，便于脱离 Flutter binding 做单测。
VoiceCatalog parseVoiceCatalogString(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('音色目录必须是 JSON 对象');
  }
  final schema = decoded['schemaVersion'];
  if (schema != 1) {
    throw FormatException('不支持的音色目录 schemaVersion: $schema');
  }
  final rawVoices = decoded['voices'];
  if (rawVoices is! List) {
    throw const FormatException('音色目录缺少 voices 数组');
  }
  final voices = <VoiceDescriptor>[];
  final seen = <String>{};
  for (final item in rawVoices) {
    if (item is! Map<String, dynamic>) continue;
    final v = VoiceDescriptor.fromJson(item);
    if (!seen.add(v.id)) {
      throw FormatException('音色目录存在重复 id: ${v.id}');
    }
    voices.add(v);
  }
  if (voices.isEmpty) {
    throw const FormatException('音色目录为空');
  }
  final defaultId = (decoded['defaultVoiceId'] ?? '').toString();
  if (defaultId.isNotEmpty && !seen.contains(defaultId)) {
    throw FormatException('默认音色 $defaultId 不在目录中');
  }
  return VoiceCatalog._(
    voices: List<VoiceDescriptor>.unmodifiable(voices),
    defaultVoiceId: defaultId.isEmpty ? voices.first.id : defaultId,
  );
}

/// 只读音色目录。
class VoiceCatalog {
  const VoiceCatalog._({
    required this.voices,
    required this.defaultVoiceId,
  });

  final List<VoiceDescriptor> voices;
  final String defaultVoiceId;

  /// 从 assets 加载；加载失败时回退到内置最小目录，绝不阻塞启动。
  static Future<VoiceCatalog> load({String asset = kVoiceCatalogAsset}) async {
    try {
      final raw = await rootBundle.loadString(asset);
      return parseVoiceCatalogString(raw);
    } catch (_) {
      return fallback();
    }
  }

  /// 内置最小目录：只有语义位，全部 pending。
  ///
  /// 这是**启动兜底**，不是正式音源；不得据此启用任何音源。
  static VoiceCatalog fallback() {
    const pendingLicense = VoiceLicense(status: VoiceLicenseStatus.pending);
    const pendingBindings = <String, VoiceBinding>{
      'flutter_tts': VoiceBinding(
        engine: 'flutter_tts',
        licenseStatus: VoiceLicenseStatus.pending,
      ),
      'piper_vits': VoiceBinding(
        engine: 'piper_vits',
        licenseStatus: VoiceLicenseStatus.pending,
      ),
    };
    return const VoiceCatalog._(
      voices: <VoiceDescriptor>[
        VoiceDescriptor(
          id: kDefaultVoiceId,
          label: 'V1 女声（默认）',
          gender: 'female',
          license: pendingLicense,
          bindings: pendingBindings,
          status: 'experimental',
        ),
        VoiceDescriptor(
          id: kV3VoiceId,
          label: 'V3 男声（可选）',
          gender: 'male',
          license: pendingLicense,
          bindings: pendingBindings,
          status: 'experimental',
        ),
      ],
      defaultVoiceId: kDefaultVoiceId,
    );
  }

  VoiceDescriptor? byId(String id) {
    for (final v in voices) {
      if (v.id == id) return v;
    }
    return null;
  }

  bool contains(String id) => byId(id) != null;

  /// 已在目录中的音色才可作为 activeVoiceId。
  String normalize(String? id) => (id != null && contains(id)) ? id : defaultVoiceId;

  /// 允许进入正式分发的音色。当前 G1/G3 未关闭时为空。
  List<VoiceDescriptor> get productionEligible =>
      voices.where((v) => v.isProductionEligible).toList(growable: false);

  /// 正式构建不允许暴露 pending/实验音色为可选正式项。
  List<VoiceDescriptor> selectableFor({required AppEnv env}) {
    if (env == AppEnv.prod) return productionEligible;
    return voices;
  }

  /// 校验目录不得把试听代号写成供应商 Voice ID。
  ///
  /// 当前 V1/V3 bindings 必须保持 voiceId/modelId = null。
  List<String> get integrityIssues {
    final issues = <String>[];
    for (final v in voices) {
      if (v.id != kDefaultVoiceId && v.id != kV3VoiceId) {
        // 未来新增正式音色允许有真实 ID，但必须授权确认。
        if (!v.license.isConfirmed &&
            v.bindings.values.any((b) => b.voiceId != null || b.modelId != null)) {
          issues.add('${v.id}: 未授权音色不得带供应商 ID');
        }
      } else if (v.bindings.values.any((b) => b.voiceId != null || b.modelId != null)) {
        issues.add('${v.id}: 试听语义位不得硬编码供应商 Voice ID');
      }
    }
    return issues;
  }
}
