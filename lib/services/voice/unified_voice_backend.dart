/// S1-B 统一语音服务的真实播放委托层。
///
/// 设计边界：
/// - 业务层只依赖 [UnifiedVoiceService] 的语义 ID 与 purpose；
/// - 供应商 Voice ID / 模型 ID 只从 [VoiceBinding] 进入本文件，业务代码不可见；
/// - 本文件只做「委托到现有引擎」，不增加第二套配置，不生成正式音频；
/// - 三条历史分叉（speakAtRate / auditionVoice / HD 失败回落）仍属 S1-C，
///   本文件不删除它们，也不新增静默回落。
library;

import '../hd_voice.dart';
import '../loaders.dart';
import '../voice_speed.dart';
import 'voice_descriptor.dart';

/// 统一服务的显式错误码。禁止用 bool false 让调用方猜原因。
enum UnifiedVoiceErrorCode {
  none,
  notInitialized,
  pendingLicense,
  unsupportedVoice,
  resourceUnavailable,
  backendUnavailable,
  backendFailure,
}

/// 一次统一发声的结果。
class UnifiedVoiceResult {
  const UnifiedVoiceResult({
    required this.ok,
    this.errorCode = UnifiedVoiceErrorCode.none,
    this.message,
    this.semanticVoiceKey,
    this.engine,
  });

  final bool ok;
  final UnifiedVoiceErrorCode errorCode;
  final String? message;
  final String? semanticVoiceKey;
  final String? engine;

  static const okResult = UnifiedVoiceResult(ok: true);

  factory UnifiedVoiceResult.failure(
    UnifiedVoiceErrorCode code, {
    String? message,
    String? semanticVoiceKey,
    String? engine,
  }) {
    return UnifiedVoiceResult(
      ok: false,
      errorCode: code,
      message: message,
      semanticVoiceKey: semanticVoiceKey,
      engine: engine,
    );
  }
}

/// 可替换的底层引擎适配器。
///
/// 未来换供应商时只需替换实现，不改业务调用点或语义目录。
abstract class UnifiedVoiceBackend {
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  });

  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  });

  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  });

  Future<void> stop();
}

/// 复用当前 TtsService / HdVoiceService 的兼容适配器。
///
/// 注意：这里不改变底层服务的内部行为；历史静默回落仍由 S1-C 负责收口。
/// 当前所有 V1/V3 均为 pending，统一服务会在调用本适配器前 fail-closed，
/// 因此本适配器不会在 pending 状态下发声。
class LegacyVoiceBackend implements UnifiedVoiceBackend {
  LegacyVoiceBackend({
    required TtsService tts,
    HdVoiceService? hdVoice,
  })  : _tts = tts,
        _hdVoice = hdVoice;

  final TtsService _tts;
  final HdVoiceService? _hdVoice;

  double? _speakSpeed(double? rateFactor) {
    if (rateFactor == null || !rateFactor.isFinite || rateFactor <= 0) {
      return null;
    }
    return VoiceSpeed.hdForRate(rateFactor);
  }

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final engine = binding?.engine ?? 'flutter_tts';
    if (engine == 'piper_vits') {
      final hd = _hdVoice;
      if (hd == null || !hd.active) {
        return UnifiedVoiceResult.failure(
          UnifiedVoiceErrorCode.resourceUnavailable,
          message: '离线音色未就绪',
          semanticVoiceKey: semanticVoiceKey,
          engine: engine,
        );
      }
      final ok = await hd.speak(text, speed: _speakSpeed(rateFactor));
      return ok
          ? UnifiedVoiceResult(
              ok: true,
              semanticVoiceKey: semanticVoiceKey,
              engine: engine,
            )
          : UnifiedVoiceResult.failure(
              UnifiedVoiceErrorCode.backendFailure,
              message: '离线音色合成失败',
              semanticVoiceKey: semanticVoiceKey,
              engine: engine,
            );
    }
    final ok = await _tts.speak(text);
    return ok
        ? UnifiedVoiceResult(
            ok: true,
            semanticVoiceKey: semanticVoiceKey,
            engine: engine,
          )
        : UnifiedVoiceResult.failure(
            UnifiedVoiceErrorCode.backendFailure,
            message: '系统语音播放失败',
            semanticVoiceKey: semanticVoiceKey,
            engine: engine,
          );
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final ok = await _tts.speakAndWait(text);
    return ok
        ? UnifiedVoiceResult(
            ok: true,
            semanticVoiceKey: semanticVoiceKey,
            engine: binding?.engine ?? 'flutter_tts_live',
          )
        : UnifiedVoiceResult.failure(
            UnifiedVoiceErrorCode.backendFailure,
            message: '顺序朗读失败',
            semanticVoiceKey: semanticVoiceKey,
            engine: binding?.engine ?? 'flutter_tts_live',
          );
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final engine = binding?.engine ?? 'flutter_tts';
    final ok = await _tts.synthesizeToFile(
      text,
      fullPath,
      hd: engine == 'piper_vits',
      rate: rateFactor ?? 1.0,
    );
    return ok
        ? UnifiedVoiceResult(
            ok: true,
            semanticVoiceKey: semanticVoiceKey,
            engine: engine,
          )
        : UnifiedVoiceResult.failure(
            UnifiedVoiceErrorCode.backendFailure,
            message: '音频合成失败',
            semanticVoiceKey: semanticVoiceKey,
            engine: engine,
          );
  }

  @override
  Future<void> stop() async {
    await _tts.stop();
    await _hdVoice?.stop();
  }
}
