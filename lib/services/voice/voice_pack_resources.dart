/// 正式离线音色的发音包资源适配（prod 下载 / 就绪 / 激活）。
///
/// 与 dev 的 [DevVoiceResources]（S4 在线音源）平行、互不替代：
/// - 只有目录里「已确认授权」的 `piper_vits` 绑定才会映射到发音包；
/// - 包的身份 = `binding.modelId` 与 `version.json` `voiceModel.voices[].modelVersion`
///   相等（不按名字猜、不按顺序取第一个）；
/// - 未下载 / 未激活就如实返回未就绪，不伪造可用、不回落系统 TTS。
library;

import '../hd_voice.dart';
import '../hd_voice_types.dart';
import 'voice_catalog.dart';
import 'voice_descriptor.dart';

/// 语义音色绑定 → 发音包 id（`manifest.name`）；没有对应包返回 null。
///
/// 只在「绑定已确认授权 + 带 modelId」时生效；dev 的 pending 语义位永远映射不到包。
String? hdPackIdForBinding(
    Iterable<HdVoiceOption> voices, VoiceBinding? binding) {
  if (binding == null || binding.engine != 'piper_vits') return null;
  if (!binding.isConfirmed) return null;
  final modelId = binding.modelId;
  if (modelId == null || modelId.isEmpty) return null;
  for (final v in voices) {
    if (v.manifest.modelVersion == modelId) return v.id;
  }
  return null;
}

/// 目录音色 → 发音包 id（`binding.modelId` 对齐 `modelVersion`）。
String? hdPackIdForVoice(HdVoiceService hd, VoiceDescriptor? voice) {
  if (voice == null) return null;
  return hdPackIdForBinding(hd.voices, voice.bindingFor.piperVits);
}

/// 当前生效发音包是否正是该语义位绑定的那个包（且已就绪、已启用）。
bool hdPackActiveForVoice(HdVoiceService hd, VoiceDescriptor? voice) {
  final id = hdPackIdForVoice(hd, voice);
  return id != null && hd.isActive(id);
}

/// 启动/切换时对齐生效包：该语义位的包已下载、但当前生效的是别的包（或未启用）时，
/// 切到它。只切「已下载且校验通过」的包；未下载时什么都不做（由 UI 引导下载）。
Future<void> syncHdPackForVoice(
    HdVoiceService hd, VoiceDescriptor? voice) async {
  final id = hdPackIdForVoice(hd, voice);
  if (id == null) return;
  if (!hd.isReady(id) || hd.isActive(id)) return;
  await hd.selectVoice(id);
}

/// 正式离线音色资源适配接口（设置页全局音色卡用，按语义 ID 寻址）。
abstract class VoicePackResources {
  /// 包已下载且校验通过。
  bool ready(String semanticVoiceId);

  /// 包正在下载。
  bool downloading(String semanticVoiceId);

  /// 下载进度 0..1；无进度返回 null。
  double? progress(String semanticVoiceId);

  /// 最近一次下载失败原因；无错误返回 null。
  String? error(String semanticVoiceId);

  /// 下载（下载完成即激活并启用该发音包）。
  Future<void> download(String semanticVoiceId, {bool retry = false});

  /// 全局切到该语义位后的同步钩子：把发音包切到该语义位绑定的那一个。
  Future<void> activate(String semanticVoiceId);
}

/// 基于 [HdVoiceService] 的正式离线音色资源实现。
class HdVoicePackResources implements VoicePackResources {
  HdVoicePackResources({required this.hd, required this.catalog});

  final HdVoiceService hd;
  final VoiceCatalog catalog;

  String? _packId(String semanticVoiceId) =>
      hdPackIdForVoice(hd, catalog.byId(semanticVoiceId));

  @override
  bool ready(String semanticVoiceId) {
    final p = _packId(semanticVoiceId);
    return p != null && hd.isReady(p);
  }

  @override
  bool downloading(String semanticVoiceId) {
    final p = _packId(semanticVoiceId);
    return p != null && hd.isDownloading(p);
  }

  @override
  double? progress(String semanticVoiceId) {
    final p = _packId(semanticVoiceId);
    if (p == null) return null;
    final pr = hd.progressFor(p);
    if (pr == null || pr.total <= 0) return null;
    return (pr.received / pr.total).clamp(0.0, 1.0);
  }

  @override
  String? error(String semanticVoiceId) {
    final p = _packId(semanticVoiceId);
    return p == null ? null : hd.errorFor(p);
  }

  @override
  Future<void> download(String semanticVoiceId, {bool retry = false}) async {
    final p = _packId(semanticVoiceId);
    if (p == null) return;
    await hd.downloadVoice(p, retry: retry);
  }

  @override
  Future<void> activate(String semanticVoiceId) async {
    final p = _packId(semanticVoiceId);
    if (p == null) return;
    if (hd.isReady(p)) await hd.selectVoice(p);
  }
}
