/// 统一语音服务入口（S1-A 门面 + S1-B 真实委托）。
///
/// 边界：
/// - 业务层只传文本、语义 ID（由 settings 持有）和 purpose；
/// - 供应商 Voice ID / 模型 ID 只从 [VoiceBinding] 进入委托层；
/// - pending 音色 fail-closed，不因为本地有模型就自动允许播放；
/// - 三条历史强制分叉与磨耳朵 WAV 队列仍保留到 S1-C/S1-D，本文件不偷改。
library;

import 'unified_voice_backend.dart';
import 'voice_catalog.dart';
import 'voice_descriptor.dart';
import 'voice_settings.dart';

/// 双轴语速来源（D10）。
enum VoiceRateSource { global, scenario, explicit, fallback }

/// 语速意图：rate 是倍率语义（0.75/1.0/1.25），不是供应商引擎裸参数。
class VoiceRateIntent {
  const VoiceRateIntent({
    this.rate,
    this.purpose = VoicePurpose.dynamicSpeech,
    this.source = VoiceRateSource.global,
  });

  final double? rate;
  final VoicePurpose purpose;
  final VoiceRateSource source;

  /// 听辨训练必须显式声明 purpose，避免误用普通朗读参数。
  bool get isListeningPick => purpose == VoicePurpose.listeningPick;
}

/// D10 双轴语速策略。
///
/// - [globalFactor] 来自 `ttsSpeed`，是用户全局朗读偏好；
/// - [scenarioFactor] 来自 `listen_speed_overrides`，是磨耳朵按级别记忆的内容轴倍速；
/// - 旧 key 本阶段都保留，物理迁移属后续阶段。
class VoiceRatePolicy {
  const VoiceRatePolicy({
    required this.globalFactor,
    this.scenarioFactor,
  });

  final double Function() globalFactor;
  final double? Function(String? levelKey)? scenarioFactor;
}

bool _validFactor(double? v) =>
    v != null && v.isFinite && v > 0 && v <= 4.0;

/// 纯函数：统一解析全局轴 / 场景轴 / 显式覆盖的优先级（D10 双轴契约）。
///
/// 优先级：显式覆盖 > 场景轴（仅 article/preGenerated）> 全局轴 > 默认 1.0。
/// - `audition` 固定标准试听速率，不污染用户档位（S1-A 决策 §6.3 D10）。
/// - `listeningPick` 按 `ttsSpeed` 全局轴派生，不读内容轴（同上）；
///   听辨 UI 的三档变速是 `listenRates(scale:)` 的教学相对差异，不是第二套配置。
/// 非法显式值不污染全局值，回落默认档。
VoiceRateIntent resolveVoiceRate({
  required VoicePurpose purpose,
  required double globalFactor,
  double? scenarioFactor,
  double? explicitFactor,
}) {
  if (purpose == VoicePurpose.audition) {
    return const VoiceRateIntent(
      rate: 1.0,
      purpose: VoicePurpose.audition,
      source: VoiceRateSource.fallback,
    );
  }
  if (_validFactor(explicitFactor)) {
    return VoiceRateIntent(
      rate: explicitFactor,
      purpose: purpose,
      source: VoiceRateSource.explicit,
    );
  }
  final sceneAxis = purpose == VoicePurpose.article ||
      purpose == VoicePurpose.preGenerated;
  if (sceneAxis && _validFactor(scenarioFactor)) {
    return VoiceRateIntent(
      rate: scenarioFactor,
      purpose: purpose,
      source: VoiceRateSource.scenario,
    );
  }
  if (_validFactor(globalFactor)) {
    return VoiceRateIntent(
      rate: globalFactor,
      purpose: purpose,
      source: VoiceRateSource.global,
    );
  }
  return const VoiceRateIntent(
    rate: 1.0,
    source: VoiceRateSource.fallback,
  );
}

/// 统一语音服务门面 + 真实委托。
class UnifiedVoiceService {
  UnifiedVoiceService({
    required this.settings,
    required this.catalog,
    required bool Function() offlinePackReady,
    void Function(String event, Map<String, dynamic> params)? onEvent,
    UnifiedVoiceBackend? backend,
    VoiceRatePolicy? ratePolicy,
    bool Function()? resourceFailed,
  })  : _offlinePackReady = offlinePackReady,
        _resourceFailed = resourceFailed,
        _onEvent = onEvent,
        _backend = backend,
        _ratePolicy = ratePolicy;

  final VoiceSettings settings;
  final VoiceCatalog catalog;
  final bool Function() _offlinePackReady;
  final bool Function()? _resourceFailed;
  final void Function(String event, Map<String, dynamic> params)? _onEvent;
  final UnifiedVoiceBackend? _backend;
  final VoiceRatePolicy? _ratePolicy;

  UnifiedVoiceResult _lastResult = UnifiedVoiceResult.okResult;

  /// 配置是否已装配完成（未装配时不得发声）。
  bool get isInitialized => settings.isInitialized;

  /// 统一入口的语义 ID；业务层不应再读取旧的四个 key。
  String get activeVoiceId => settings.activeVoiceId;

  VoiceDescriptor? get activeVoice => settings.activeVoice;

  /// 统一缓存键前缀：包含语义 ID，使切音色后旧缓存不复用。
  ///
  /// 真正的缓存键改造在 S5/F；这里只提供语义维度，不触碰现有
  /// `listening_audio.dart` 的键算法。
  String get semanticVoiceKey => 'semantic:$activeVoiceId';

  /// 供后续缓存/诊断使用的统一 voiceKey。
  String get voiceKey => semanticVoiceKey;

  /// 最近一次统一发声的显式结果。
  UnifiedVoiceResult get lastResult => _lastResult;

  String? get lastError => _lastResult.message;

  UnifiedVoiceErrorCode get lastErrorCode => _lastResult.errorCode;

  /// 当前音色是否可进入正式分发（G1/G3 未关闭时为 false）。
  bool get isProductionEligible => settings.activeIsProductionEligible;

  /// 当前音色是否走「dev 开发测试音色能力」通路。
  /// 这只是一次显式标记，不改变正式授权状态，也不放宽资源闸门。
  bool get devTestVoiceActive => settings.devTestVoiceAllowed(activeVoiceId);

  /// 统一 readiness 查询：不静默降级，只返回状态。
  VoiceReadiness get readiness => settings.readinessFor(
        offlinePackReady: _offlinePackReady(),
        resourceFailed: _resourceFailed?.call() ?? false,
      );

  /// 当前音色是否具备可播放条件。
  ///
  /// 未授权/未下载均返回 false；调用方应显示显式提示，
  /// 而不是自动切到系统 TTS。
  bool get canSpeak => readiness == VoiceReadiness.ready;

  /// 语速意图归一化（兼容 S1-A 测试）：非法值回落 null，由现有引擎用默认档。
  VoiceRateIntent normalizeRate(double? rate, VoicePurpose purpose) {
    if (rate == null || rate.isNaN || rate <= 0) {
      return VoiceRateIntent(purpose: purpose);
    }
    return VoiceRateIntent(rate: rate, purpose: purpose);
  }

  /// 用户全局朗读偏好倍率（`ttsSpeed`，D10 全局轴）；未装配策略时默认 1.0。
  ///
  /// 供听辨等「以全局档位为教学相对差异基准」的调用方读取，避免它们绕过统一入口直读旧 TTS。
  double get globalRateFactor => _ratePolicy?.globalFactor.call() ?? 1.0;

  /// D10 真实解析：把全局轴和场景轴合成为本次调用的倍率。
  VoiceRateIntent resolveRate(
    VoicePurpose purpose, {
    double? explicitFactor,
    String? levelKey,
  }) {
    final scenario = _ratePolicy?.scenarioFactor?.call(levelKey);
    final global = _ratePolicy?.globalFactor.call() ?? 1.0;
    return resolveVoiceRate(
      purpose: purpose,
      globalFactor: global,
      scenarioFactor: scenario,
      explicitFactor: explicitFactor,
    );
  }

  /// 按 purpose 选择目录 binding。供应商 ID 永远留在 binding 内。
  VoiceBinding? bindingFor(VoicePurpose purpose) {
    final v = settings.activeVoice;
    if (v == null) return null;
    switch (purpose) {
      case VoicePurpose.listeningPick:
        return v.bindingFor.piperVits ?? v.bindingFor.flutterTts;
      case VoicePurpose.article:
      case VoicePurpose.preGenerated:
        return v.bindingFor.preGenerated ??
            v.bindingFor.piperVits ??
            v.bindingFor.flutterTts;
      case VoicePurpose.audition:
      case VoicePurpose.dynamicSpeech:
        return v.bindingFor.flutterTts ?? v.bindingFor.piperVits;
    }
  }

  UnifiedVoiceResult? _guard() {
    if (!settings.isInitialized) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.notInitialized,
        message: '语音配置尚未就绪',
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    final v = settings.activeVoice;
    if (v == null) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.unsupportedVoice,
        message: '当前音色不在目录中',
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    // 只有「dev 开发测试音色能力」显式开启且命中白名单时，才跳过授权/status 两道；
    // 这不是把 pending 伪装成 confirmed，正式目录与发版闸一字未改，prod 恒不走此路。
    // 资源闸（canSpeak / bindings / 完整性）在下方照旧执行。
    final devTestVoice = settings.devTestVoiceAllowed(v.id);
    if (!v.license.isConfirmed && !devTestVoice) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.pendingLicense,
        message: '该音色授权尚未确认，暂不可播放',
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    if (v.status != 'active' && !devTestVoice) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.unsupportedVoice,
        message: '该音色尚未启用',
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    if (!canSpeak) {
      // 资源缺失 / 校验失败 / 无引擎绑定是三种不同的用户处置路径，
      // 不能共用一个「资源不可用」把真实状态糊掉；授权状态已在上面单独拦截。
      final r = readiness;
      final message = switch (r) {
        VoiceReadiness.needsDownload => '音色资源尚未下载',
        VoiceReadiness.failed => '音色资源校验失败，请重新下载',
        VoiceReadiness.unsupported => '当前音色没有可用引擎绑定',
        VoiceReadiness.ready => '音色资源不可用',
      };
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.resourceUnavailable,
        message: message,
        semanticVoiceKey: semanticVoiceKey,
      );
    }
    return null;
  }

  Future<UnifiedVoiceResult> _delegate(
    String text,
    Future<UnifiedVoiceResult> Function(
            UnifiedVoiceBackend backend, VoiceRateIntent intent)
        call, {
    required VoicePurpose purpose,
    required double? explicitFactor,
    required String? levelKey,
  }) async {
    final guarded = _guard();
    if (guarded != null) {
      _lastResult = guarded;
      _emit('voice_speak_blocked', {
        'semanticKey': semanticVoiceKey,
        'purpose': purpose.name,
        'reason': guarded.errorCode.name,
      });
      return guarded;
    }
    final intent = resolveRate(purpose,
        explicitFactor: explicitFactor, levelKey: levelKey);
    final binding = bindingFor(purpose);
    if (binding == null) {
      _lastResult = UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.unsupportedVoice,
        message: '当前音色没有可用的引擎绑定',
        semanticVoiceKey: semanticVoiceKey,
      );
      return _lastResult;
    }
    final backend = _backend;
    if (backend == null) {
      _lastResult = UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendUnavailable,
        message: '语音播放适配器未装配',
        semanticVoiceKey: semanticVoiceKey,
      );
      return _lastResult;
    }
    try {
      // 阶段3：统一计算结果必须真正进入播放调用，不能只停留在埋点的 rateSource。
      _lastResult = await call(backend, intent);
    } catch (e) {
      _lastResult = UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendFailure,
        message: '语音播放失败：$e',
        semanticVoiceKey: semanticVoiceKey,
        engine: binding.engine,
      );
    }
    _emit('voice_speak', {
      'semanticKey': semanticVoiceKey,
      'purpose': purpose.name,
      'rateSource': intent.source.name,
      // 阶段3：把实际下发到 Backend 的倍率一起记下，便于核对
      // 「计算结果 = 实际播放参数」，而不是只有来源名。
      'rate': intent.rate,
      'success': _lastResult.ok,
      'error': _lastResult.errorCode.name,
      // 显式标记本次发声走 dev 测试承载，便于与正式授权发声分口径审计。
      'devTestVoice': devTestVoiceActive,
    });
    return _lastResult;
  }

  /// 真实发声入口。业务层只传文本与 purpose，不传供应商 ID。
  Future<UnifiedVoiceResult> speak(
    String text, {
    VoicePurpose purpose = VoicePurpose.dynamicSpeech,
    double? rate,
    String? levelKey,
  }) {
    return _delegate(
      text,
      (b, intent) => b.speak(
        text,
        binding: bindingFor(purpose),
        semanticVoiceKey: semanticVoiceKey,
        rateFactor: intent.rate,
      ),
      purpose: purpose,
      explicitFactor: rate,
      levelKey: levelKey,
    );
  }

  /// 顺序朗读：S1-C 分叉在本阶段保留，但调用方已统一到门面。
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    VoicePurpose purpose = VoicePurpose.dynamicSpeech,
    String? levelKey,
  }) {
    return _delegate(
      text,
      (b, intent) => b.speakAndWait(
        text,
        binding: bindingFor(purpose),
        semanticVoiceKey: semanticVoiceKey,
        rateFactor: intent.rate,
      ),
      purpose: purpose,
      explicitFactor: null,
      levelKey: levelKey,
    );
  }

  /// 磨耳朵 WAV 合成入口。S1-D 才接入队列，本阶段只建立契约。
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    VoicePurpose purpose = VoicePurpose.article,
    double? rate,
    String? levelKey,
  }) {
    return _delegate(
      text,
      (b, intent) => b.synthesizeToFile(
        text,
        fullPath,
        binding: bindingFor(purpose),
        semanticVoiceKey: semanticVoiceKey,
        rateFactor: intent.rate,
      ),
      purpose: purpose,
      explicitFactor: rate,
      levelKey: levelKey,
    );
  }

  /// 设置页唯一入口：写全局语义 ID，不直接碰供应商 ID。
  ///
  /// [requireEligible] 默认 false 保持迁移/测试兼容；用户主动切换必须传 true，
  /// 由 [VoiceSettings.setActiveVoiceId] 做配置层资格兜底（不依赖 UI 禁用）。
  Future<bool> selectVoice(String id, {bool requireEligible = false}) =>
      settings.setActiveVoiceId(id, requireEligible: requireEligible);

  /// 目标音色不可选的显式原因（供 UI/对话框复用，避免多处猜测状态）。
  String? voiceSelectionIssue(String id) => settings.selectionIssue(id);

  Future<void> stop() async {
    await _backend?.stop();
  }

  /// 统一入口的调用契约（记录意图，真实发声由 [speak] 完成）。
  Map<String, Object?> describeSpeechIntent(
    String text, {
    double? rate,
    VoicePurpose purpose = VoicePurpose.dynamicSpeech,
    String? levelKey,
  }) {
    final intent = resolveRate(purpose,
        explicitFactor: rate, levelKey: levelKey);
    final issue = _validate(text);
    final result = <String, Object?>{
      'voiceId': activeVoiceId,
      'semanticKey': semanticVoiceKey,
      'purpose': intent.purpose.name,
      'rate': intent.rate,
      'rateSource': intent.source.name,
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
