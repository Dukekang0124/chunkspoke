/// V1/V3 开发测试音色承载（仅 dev flavor + `CS_DEV_VOICE=true` 生效）。
///
/// 事实记录（2026-12-17 核验，证据见交付报告 A 节）：
/// - 用户指定的 S4_V1 / S4_V3 原始素材是 `…磨耳朵音频P1-2026-12-08\samples\full\` 下
///   两个 140 s 预生成 MP3（SHA256 `23d858cd…` / `76b6e444…`），不是模型权重；
/// - 它们的真实音源身份 = Edge Read Aloud / Azure Neural 云端音色：
///   V1 = `en-US-AvaMultilingualNeural`（女声）、V3 = `en-US-AndrewMultilingualNeural`（男声）
///   （答案文件、generate_edge.py、out/meta/*.json、在线 list_voices 复核一致）；
/// - 因此 dev 承载走「同名音色的 Edge 在线合成通道」生成任意文本，**需要网络**，
///   不存在本地离线模型；本文件不绑定任何 Piper / VITS 模型，也不改正式目录。
/// - 正式目录 `assets/voice_catalog.json` 仍全 pending、不写供应商 Voice ID；
///   正式授权未完成前该通道不得进入 prod（prod 由 `resolveDevVoiceTest` + Gradle 闸双重拦住）。
library;

import '../app_env.dart';
import 'voice_catalog.dart';

/// dev 本地离线承载表：**保持为空**。
///
/// 真实 V1/V3 是云端 Azure Neural 音色，本地没有任何等价模型；
/// 任何本地模型的绑定都等于「自行选替代音色」，明确禁止。
const Map<String, String> kDevVoiceTestModels = <String, String>{};

/// 语义位对应的 dev 测试承载模型；未知语义位返回 null（不得推断）。
String? devVoiceModelFor(String? semanticId) =>
    semanticId == null ? null : kDevVoiceTestModels[semanticId];

/// 一个 dev 指定音源的完整身份（用于试听、埋点与测试断言）。
class DevS4Voice {
  const DevS4Voice({
    required this.semanticId,
    required this.displayName,
    required this.sourceName,
    required this.gender,
    required this.voiceId,
    required this.sampleSha256,
    required this.provenance,
  });

  /// 全局语义 ID（v1_default / v3_male）。
  final String semanticId;

  /// 设置页展示名（女声 S4_V1 / 男声 S4_V3）。
  final String displayName;

  /// 指定音源素材名（S4_V1 / S4_V3）。
  final String sourceName;

  final String gender;

  /// 供应商 Voice ID（仅 dev 承载层内部使用，不进正式目录）。
  final String voiceId;

  /// 原始试听 MP3 的 SHA256（身份锚点）。
  final String sampleSha256;

  /// 原始素材来源路径说明。
  final String provenance;

  bool get isFemale => gender == 'female';

  /// 网络依赖说明：云端音色必须联网，不能宣称离线。
  String get networkNote => '在线合成 · 需要网络（非离线）';
}

/// 用户指定的两个音源：S4_V1（默认女声）/ S4_V3（可选男声）。
const Map<String, DevS4Voice> kDevS4Voices = <String, DevS4Voice>{
  kDefaultVoiceId: DevS4Voice(
    semanticId: kDefaultVoiceId,
    displayName: '女声 S4_V1',
    sourceName: 'S4_V1',
    gender: 'female',
    voiceId: 'en-US-AvaMultilingualNeural',
    sampleSha256:
        '23d858cda6f02cf721774eeca14c4626f9832fa4aa08d708bb62e2d692b5f2f5',
    provenance:
        r'11-产品规划\磨耳朵音频P1-2026-12-08\samples\full\S4_V1.mp3（Edge TTS / Azure Neural Ava Multilingual）',
  ),
  kV3VoiceId: DevS4Voice(
    semanticId: kV3VoiceId,
    displayName: '男声 S4_V3',
    sourceName: 'S4_V3',
    gender: 'male',
    voiceId: 'en-US-AndrewMultilingualNeural',
    sampleSha256:
        '76b6e44455702c650b4de21c7225e2dc9a169ada0ed01c6195a9bc42a345651e',
    provenance:
        r'11-产品规划\磨耳朵音频P1-2026-12-08\samples\full\S4_V3.mp3（Edge TTS / Azure Neural Andrew Multilingual）',
  ),
};

/// 语义位 → 指定音源身份；未知返回 null（不得推断、不得替代）。
DevS4Voice? devS4VoiceFor(String? semanticId) =>
    semanticId == null ? null : kDevS4Voices[semanticId];

/// dev 测试能力覆盖的语义位集合（V1/V3 两个指定音源）。
Set<String> devVoiceTestIds() => kDevS4Voices.keys.toSet();

/// 当前运行期是否启用了 dev 测试音色能力（prod 恒 false）。
bool get devVoiceTestActive => AppEnvConfig.devVoiceTestEnabled;

/// 设置页展示 dev 音色资源状态的适配接口。
///
/// 由装配层用 S4 在线合成服务实现；UI 不直接依赖网络客户端，
/// 也保证 prod / 未开启 dev 能力时该适配器为 null，界面与阶段2完全一致。
abstract class DevVoiceResources {
  /// 该语义位的承载是否可用（S4 在线通道：已装配且当前无致命错误）。
  bool ready(String semanticId);

  /// 是否正在下载（S4 在线音源无下载过程，恒 false）。
  bool downloading(String semanticId);

  /// 下载进度 0..1；无进度返回 null。
  double? progress(String semanticId);

  /// 最近一次失败原因（含网络/服务错误）；无错误返回 null。
  String? error(String semanticId);

  /// 触发下载（S4 在线音源无需下载：不产生静默换声）。
  Future<void> download(String semanticId, {bool retry = false});

  /// 用户全局切换到该语义位后的同步钩子（S4 无需本地激活）。
  Future<void> activate(String semanticId);

  /// 独立试听该语义位的指定音源（不改变当前全局选择）。
  ///
  /// 成功返回 null；失败返回明确的可读原因（不静默降级）。
  Future<String?> audition(String semanticId);
}
