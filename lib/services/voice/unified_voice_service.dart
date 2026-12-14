/// 统一语音服务入口（S1-A）：门面 + 语义 ID 映射 + readiness 状态。
///
/// 边界（必须明确）：
/// - 本类只提供**统一入口与能力探测**，不改变任何业务模块的调用点；
///   调用收口属 S1-B（报告 §10.3）及后续包。
/// - 底层仍委托现有 [TtsService] / [HdVoiceService]，不引入新引擎、
///   不生成或替换正式音频。
/// - 语速参数只做归一化与透传；变速实现（消三条强制系统分叉）属 S1-C。
library;

import 'voice_catalog.dart';
import 'voice_descriptor.dart';
import 'voice_settings.dart';

/// 语速档位归一化结果：只描述意图，不改变现有引擎参数。
class VoiceRateIntent {
  const VoiceRateIntent({this.rate, this.purpose = VoicePurpose.dynamicSpeech});

  final double? rate;
  final VoicePurpose purpose;

  /// 听辨训练必须显式声明 purpose，避免误用普通朗读参数。
  bool get isListeningPick => purpose == VoicePurpose.listeningPick;
}

/// 统一语音服务门面。
class UnifiedVoiceService {
  UnifiedVoiceService({
    required this.settings,
    required this.catalog,
    required bool Function() offlinePackReady,
    void Function(String event, Map<String, dynamic> params)? onEvent,
  }) : _offlinePackReady = offlinePackReady,
       _onEvent = onEvent;

  final VoiceSettings settings;
  final VoiceCatalog catalog;
  final bool Function() _offlinePackReady;
  final void Function(String event, Map<String, dynamic> params)? _onEvent;

  /// 配置是否已装配完成（未装配时不得发声）。
  bool get isInitialized => settings.isInitialized;

  /// 统一入口的语义 ID；业务层不应再读取旧的四个 key。
  String get activeVoiceId => settings.activeVoiceId;

  VoiceDescriptor? get activeVoice => settings.activeVoice;

  /// 统一缓存键前缀：包含语义 ID，使切音色后旧缓存不复用。
  ///
  /// 真正的缓存键改造在 S1-B/S5；这里只提供语义维度，不触碰现有
  /// `listening_audio.dart` 的键算法。
  String get semanticVoiceKey => 'semantic:$activeVoiceId';

  /// 当前音色是否可进入正式分发（G1/G3 未关闭时为 false）。
  bool get isProductionEligible => settings.activeIsProductionEligible;

  /// 统一 readiness 查询：不静默降级，只返回状态。
  VoiceReadiness get readiness => settings.readinessFor(
        offlinePackReady: _offlinePackReady(),
      );

  /// 当前音色是否具备可播放条件。
  ///
  /// 未授权/未下载均返回 false；调用方应显示显式提示，
  /// 而不是自动切到系统 TTS（那是 S1-C/D 要消除的历史问题）。
  bool get canSpeak => readiness == VoiceReadiness.ready;

  /// 语速意图归一化。
  ///
  /// - 非法值（<=0 / NaN）回落为 null（交由现有服务用默认档）；
  /// - 听辨 purpose 只做标记，不在此处改引擎参数。
  VoiceRateIntent normalizeRate(double? rate, VoicePurpose purpose) {
    if (rate == null || rate.isNaN || rate <= 0) {
      return VoiceRateIntent(purpose: purpose);
    }
    return VoiceRateIntent(rate: rate, purpose: purpose);
  }

  /// 统一入口的调用契约（只记录意图，不执行发声）。
  ///
  /// 真实 speak 委托留在 S1-B 收口时接；本包提供可测试的统一契约，
  /// 避免"只新增一个服务类就宣称全产品已统一"。
  Map<String, Object?> describeSpeechIntent(
    String text, {
    double? rate,
    VoicePurpose purpose = VoicePurpose.dynamicSpeech,
  }) {
    final intent = normalizeRate(rate, purpose);
    final issue = _validate(text);
    final result = <String, Object?>{
      'voiceId': activeVoiceId,
      'semanticKey': semanticVoiceKey,
      'purpose': intent.purpose.name,
      'rate': intent.rate,
      'textLength': text.length,
      'readiness': readiness.name,
      'canSpeak': canSpeak,
      'productionEligible': isProductionEligible,
      'licenseStatus': settings.activeLicenseStatus.name,
      if (issue != null) 'blockReason': issue,
    };
    _emit('voice_speech_intent', result);
    return result;
  }

  String? _validate(String text) {
    if (text.trim().isEmpty) return 'empty_text';
    if (!settings.isInitialized) return 'not_initialized';
    if (!canSpeak) return readiness.name;
    return null;
  }

  void _emit(String event, Map<String, dynamic> params) {
    final cb = _onEvent;
    if (cb == null) return;
    try {
      cb(event, params);
    } catch (_) {}
  }
}
