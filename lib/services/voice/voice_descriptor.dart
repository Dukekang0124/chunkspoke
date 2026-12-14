/// 统一语音语义模型（S1-A）。
///
/// 设计约束：
/// 1. `VoiceDescriptor.id` 是**语义 ID**（如 `v1_default` / `v3_male`），
///    不是供应商 Voice ID，也绝不是 Edge TTS 试听代号本身。
/// 2. 供应商/模型标识只放在 [VoiceBinding]，未授权前保持 `pending`，
///    禁止把试听代号硬编码为真实商业 Voice ID。
/// 3. 授权状态是显式字段，**不因为架构改造而自动启用**未获准音源。
library;

/// 语义音色的商业授权状态。
///
/// 只有 `confirmed` 才代表已取得书面授权；其余状态一律不得进入 prod 分发。
enum VoiceLicenseStatus { pending, confirmed, rejected }

/// 音色在本地的可用状态。
enum VoiceReadiness {
  /// 尚未下载音色资源。
  needsDownload,

  /// 资源已下载且校验通过，可直接离线使用。
  ready,

  /// 目录声明为 offline，但当前引擎无对应 binding（如仅试听代号）。
  unsupported,

  /// 资源损坏 / 校验失败。
  failed,
}

/// 统一语音调用目的。
///
/// 目前只定义语义，不参与分派（分派属 S1-B 及后续包）。
enum VoicePurpose {
  /// 动态文本朗读（单词/词块/例句/造句等）。
  dynamicSpeech,

  /// 设置页试听。
  audition,

  /// 听辨训练（变速）。
  listeningPick,

  /// 磨耳朵 / 文章整篇。
  article,

  /// 预生成音频。
  preGenerated,
}

/// 一个语义音色到具体引擎的绑定。
///
/// [voiceId] 与 [modelId] 在授权确认前必须为 null；
/// 由目录文件提供，代码不硬编码任何供应商 ID。
class VoiceBinding {
  const VoiceBinding({
    required this.engine,
    required this.licenseStatus,
    this.voiceId,
    this.modelId,
    this.note,
  });

  /// 引擎标识：如 `flutter_tts` / `piper_vits` / `pre_generated`。
  final String engine;

  /// 该绑定的授权状态，独立于音色整体状态。
  final VoiceLicenseStatus licenseStatus;

  /// 供应商 Voice ID；未授权或未确认前为 null。
  final String? voiceId;

  /// 离线模型标识；未授权或未确认前为 null。
  final String? modelId;

  final String? note;

  bool get isConfirmed => licenseStatus == VoiceLicenseStatus.confirmed;

  factory VoiceBinding.fromJson(Map<String, dynamic> json) {
    return VoiceBinding(
      engine: (json['engine'] ?? '').toString(),
      licenseStatus: parseVoiceLicenseStatus(json['licenseStatus']),
      voiceId: _nullableString(json['voiceId']),
      modelId: _nullableString(json['modelId']),
      note: _nullableString(json['note']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'engine': engine,
        'licenseStatus': licenseStatus.name,
        if (voiceId != null) 'voiceId': voiceId,
        if (modelId != null) 'modelId': modelId,
        if (note != null) 'note': note,
      };
}

/// 音色的授权元信息。
class VoiceLicense {
  const VoiceLicense({
    required this.status,
    this.source,
    this.note,
  });

  final VoiceLicenseStatus status;

  /// 授权材料标识（如内部档案编号）；不得伪造。
  final String? source;

  final String? note;

  bool get isConfirmed => status == VoiceLicenseStatus.confirmed;

  factory VoiceLicense.fromJson(Map<String, dynamic> json) {
    return VoiceLicense(
      status: parseVoiceLicenseStatus(json['status']),
      source: _nullableString(json['source']),
      note: _nullableString(json['note']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'status': status.name,
        if (source != null) 'source': source,
        if (note != null) 'note': note,
      };
}

/// 一个全产品唯一的语义音色。
class VoiceDescriptor {
  const VoiceDescriptor({
    required this.id,
    required this.label,
    required this.gender,
    required this.license,
    required this.bindings,
    required this.status,
    this.description,
  });

  /// 语义 ID，全局唯一，如 `v1_default`。
  final String id;

  final String label;

  /// `female` / `male` / `unspecified`，仅用于展示与默认选择。
  final String gender;

  final VoiceLicense license;

  /// engine -> binding。
  final Map<String, VoiceBinding> bindings;

  /// `active` / `experimental` / `deprecated`。
  final String status;

  final String? description;

  /// 是否允许进入正式分发：必须授权确认且状态为 active。
  bool get isProductionEligible =>
      license.isConfirmed && status == 'active' &&
      bindings.values.isNotEmpty && bindings.values.every((b) => b.isConfirmed);

  /// 是否只可作为实验/试听用途（当前 V1/V3 的状态）。
  bool get isExperimentalOnly => status == 'experimental' || !license.isConfirmed;

  BindingFor get bindingFor => BindingFor._(this);

  factory VoiceDescriptor.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? '').toString().trim();
    if (id.isEmpty) throw const FormatException('音色缺少 id');
    final rawBindings = json['bindings'];
    if (rawBindings is! Map) {
      throw FormatException('音色 $id 的 bindings 非法');
    }
    final bindings = <String, VoiceBinding>{};
    rawBindings.forEach((key, value) {
      if (value is! Map<String, dynamic>) return;
      bindings[key.toString()] = VoiceBinding.fromJson(value);
    });
    final rawLicense = json['license'];
    return VoiceDescriptor(
      id: id,
      label: (json['label'] ?? id).toString(),
      gender: (json['gender'] ?? 'unspecified').toString(),
      license: rawLicense is Map<String, dynamic>
          ? VoiceLicense.fromJson(rawLicense)
          : const VoiceLicense(status: VoiceLicenseStatus.pending),
      bindings: bindings,
      status: (json['status'] ?? 'experimental').toString(),
      description: _nullableString(json['description']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'label': label,
        'gender': gender,
        'license': license.toJson(),
        'bindings': bindings.map((k, v) => MapEntry(k, v.toJson())),
        'status': status,
        if (description != null) 'description': description,
      };
}

/// 便捷读取某个引擎绑定，避免调用方直接操作 map。
class BindingFor {
  const BindingFor._(this._descriptor);

  final VoiceDescriptor _descriptor;

  VoiceBinding? get flutterTts => _descriptor.bindings['flutter_tts'];
  VoiceBinding? get piperVits => _descriptor.bindings['piper_vits'];
  VoiceBinding? get preGenerated => _descriptor.bindings['pre_generated'];
}

VoiceLicenseStatus parseVoiceLicenseStatus(Object? raw) {
  switch (raw?.toString().toLowerCase()) {
    case 'confirmed':
      return VoiceLicenseStatus.confirmed;
    case 'rejected':
      return VoiceLicenseStatus.rejected;
    default:
      return VoiceLicenseStatus.pending;
  }
}

String? _nullableString(Object? value) {
  if (value == null) return null;
  final s = value.toString().trim();
  return s.isEmpty ? null : s;
}
