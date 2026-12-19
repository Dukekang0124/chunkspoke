/// S4_V1 / S4_V3 开发测试音色服务（仅 dev + `CS_DEV_VOICE=true` 装配）。
///
/// 职责：
/// - 用 Edge 在线通道按指定音源合成任意文本（MP3，24 kHz/48 kbps）；
/// - 本地缓存（按 音色+语速+文本 的 SHA1）与顺序朗读/整篇落盘；
/// - 播放（just_audio）与完成等待；失败只报告明确原因，**不静默降级到系统 TTS/Piper**；
/// - 作为 [UnifiedVoiceBackend] 装饰器分流 S4 语义位，其余语义位保持原 legacy 路径。
///
/// 网络依赖：S4 是云端音色，必须联网合成；不提供离线包，也不宣称离线可用。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../listening_audio.dart';
import '../wav_codec.dart';
import 'dev_voice_test.dart';
import 'edge_tts_client.dart';
import 'unified_voice_backend.dart';
import 'voice_descriptor.dart';

/// S4 dev 承载的引擎标识（只出现在 dev 结果/埋点里，不进正式目录）。
const String kS4DevEngine = 'edge_tts_s4';

/// S4 失败细分（字符串值即 [UnifiedVoiceResult.failureKind]，供 UI 精确提示）。
///
/// 不再把网络/令牌/合成/加载/中断全糊成「系统语音引擎故障」。
class S4FailureKind {
  static const String network = 's4_network';
  static const String auth = 's4_auth';
  static const String synthesis = 's4_synthesis';
  static const String load = 's4_load';
  static const String interrupted = 's4_interrupted';
  static const String timeout = 's4_timeout';

  /// Edge 错误码 → 细分类。测试与 UI 都以此为准。
  static String from(EdgeTtsErrorCode code) => switch (code) {
        EdgeTtsErrorCode.network => network,
        EdgeTtsErrorCode.rejected => auth,
        EdgeTtsErrorCode.timeout => timeout,
        EdgeTtsErrorCode.noAudio => synthesis,
        EdgeTtsErrorCode.protocol => synthesis,
        EdgeTtsErrorCode.cancelled => interrupted,
      };
}

/// 脱敏诊断事件（不含任何朗读文本），仅 dev + CS_DEV_VOICE 装配。
typedef S4Diagnostic = void Function(String event, Map<String, Object?> params);

/// S4 合成/缓存可观测指标（dev 诊断与延迟回归用；不进 prod 目录）。
class S4SynthesisMetrics {
  int requests = 0;
  int cacheHits = 0;
  int collisions = 0;
  int failures = 0;
  int totalRequestMs = 0;
  int lastRequestMs = 0;
  int maxRequestMs = 0;

  Map<String, int> snapshot() => <String, int>{
        'requests': requests,
        'cacheHits': cacheHits,
        'collisions': collisions,
        'failures': failures,
        'totalRequestMs': totalRequestMs,
        'lastRequestMs': lastRequestMs,
        'maxRequestMs': maxRequestMs,
      };
}

/// S4 试听固定文本：口播里直接报出音源名，便于人工确认当前播放的是哪一个。
String s4AuditionText(DevS4Voice voice) =>
    "Hello, this is ${voice.sourceName}. I'd like a cup of coffee.";

/// 播放输出抽象：生产用 just_audio，测试注入假实现（不依赖平台通道）。
abstract class S4AudioOutput {
  Future<void> load(String path);
  Future<void> play();
  Future<void> stop();
  Stream<void> get onCompleted;
  Future<void> dispose();
}

/// just_audio 实现：每次 `load` 换文件，`completed` 状态即播完。
class JustAudioS4Output implements S4AudioOutput {
  JustAudioS4Output() : _player = AudioPlayer();

  final AudioPlayer _player;

  @override
  Stream<void> get onCompleted => _player.playerStateStream
      .where((s) => s.processingState == ProcessingState.completed)
      .map((_) {});

  @override
  Future<void> load(String path) => _player.setFilePath(path);

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> dispose() => _player.dispose();
}

/// S4 指定音源合成/播放服务。
class S4VoiceService {
  S4VoiceService({
    required EdgeTtsTransport transport,
    required this.cacheDir,
    S4AudioOutput Function()? outputFactory,
    S4Diagnostic? onDiagnostic,
  })  : _transport = transport,
        _outputFactory = outputFactory ?? JustAudioS4Output.new,
        _onDiagnostic = onDiagnostic;

  final EdgeTtsTransport _transport;
  final String cacheDir;
  final S4AudioOutput Function() _outputFactory;
  final S4Diagnostic? _onDiagnostic;

  final Map<String, List<int>> _mem = <String, List<int>>{};
  final Map<String, String> _errors = <String, String>{};
  final Map<String, String> _failureKinds = <String, String>{};

  /// 同一 key 的并发合成共享同一个 Future，避免预取与主链重复请求。
  final Map<String, Future<File>> _inFlight = <String, Future<File>>{};

  /// 真实 TTS 请求的可观测指标（仅统计实际发出的联网合成）。
  final S4SynthesisMetrics metrics = S4SynthesisMetrics();
  String? _lastError;

  S4AudioOutput? _output;
  StreamSubscription<void>? _doneSub;
  Completer<bool>? _pending;
  int _token = 0;

  /// 当前进行中的 load 完成时释放；新播放必须等待它，避免 just_audio 的
  /// setFilePath 在加载未完成时被并发调用抛出 PlayerInterruptedException。
  Completer<void>? _loadGate;

  /// 该语义位最近一次失败原因（可读中文）；无错误返回 null。
  String? errorFor(String semanticId) => _errors[semanticId];

  /// 该语义位最近一次失败细分类（[S4FailureKind]）；无错误返回 null。
  String? failureKindFor(String semanticId) => _failureKinds[semanticId];

  /// 最近一次失败原因。
  String? get lastError => _lastError;

  void _diag(String event, Map<String, Object?> params) {
    _onDiagnostic?.call(event, params);
  }

  /// 测试/诊断：当前缓存命中数。
  int get memoryCacheSize => _mem.length;

  /// 缓存键包含语义音色位、供应商 Voice ID、倍率与文本。
  ///
  /// 语义位进键是刻意加固：即便未来两个音色位绑定到同一个 Voice ID，
  /// 也不会把 S4_V1 的合成结果误用于 S4_V3。
  String cacheKeyFor(DevS4Voice voice, String text, double rate) =>
      _keyFor(voice.semanticId, voice.voiceId, text, rate);

  String _keyFor(
    String semanticId,
    String voiceId,
    String text,
    double rate,
  ) =>
      sha1
          .convert(utf8.encode('$semanticId|$voiceId|${edgeRateString(rate)}|$text'))
          .toString();

  void _recordFailure(
    String semanticId,
    String message, {
    String kind = S4FailureKind.synthesis,
  }) {
    _errors[semanticId] = message;
    _failureKinds[semanticId] = kind;
    _lastError = message;
  }

  void _clearFailure(String semanticId) {
    _errors.remove(semanticId);
    _failureKinds.remove(semanticId);
  }

  /// 合成到缓存文件（命中内存/磁盘缓存直接复用）。失败抛 [EdgeTtsException]。
  ///
  /// 并发去重：同一语义位 + Voice ID + 倍率 + 文本只发出一次真实 TTS 请求，
  /// 后来者等待同一个 Future（预取与主链并发时不会重复联网）。
  Future<File> ensureAudioFile(
    DevS4Voice voice,
    String text, {
    double rateFactor = 1.0,
  }) async {
    final t = text.trim();
    if (t.isEmpty) {
      throw EdgeTtsException(EdgeTtsErrorCode.protocol, '朗读文本为空');
    }
    final key = _keyFor(voice.semanticId, voice.voiceId, t, rateFactor);
    final file = File(p.join(cacheDir, '$key.mp3'));
    final cached = _mem[key];
    if (cached != null && await file.exists()) {
      metrics.cacheHits++;
      _clearFailure(voice.semanticId);
      _lastError = null;
      return file;
    }
    final inflight = _inFlight[key];
    if (inflight != null) {
      metrics.collisions++;
      return inflight;
    }
    final pending = _ensureUncached(voice, t, key, file, rateFactor);
    _inFlight[key] = pending;
    try {
      return await pending;
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<File> _ensureUncached(
    DevS4Voice voice,
    String text,
    String key,
    File file,
    double rateFactor,
  ) async {
    if (await file.exists() && await file.length() > 0) {
      final bytes = await file.readAsBytes();
      if (audioDurationSecondsFromBytes(bytes) != null) {
        _mem[key] = bytes;
        metrics.cacheHits++;
        _clearFailure(voice.semanticId);
        _lastError = null;
        return file;
      }
      // 缓存内容损坏（截断/非 MP3）：删除后重新合成，绝不交给播放器。
      try {
        await file.delete();
      } catch (_) {}
    }
    final sw = Stopwatch()..start();
    try {
      final bytes = await _transport.synthesize(
        voiceId: voice.voiceId,
        text: text,
        rateFactor: rateFactor,
      );
      metrics.requests++;
      metrics.lastRequestMs = sw.elapsedMilliseconds;
      metrics.totalRequestMs += metrics.lastRequestMs;
      if (metrics.lastRequestMs > metrics.maxRequestMs) {
        metrics.maxRequestMs = metrics.lastRequestMs;
      }
      await Directory(cacheDir).create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(file.path);
      _mem[key] = bytes;
      _clearFailure(voice.semanticId);
      _lastError = null;
      return file;
    } on EdgeTtsException catch (e) {
      metrics.requests++;
      metrics.failures++;
      metrics.lastRequestMs = sw.elapsedMilliseconds;
      _recordFailure(voice.semanticId, e.message,
          kind: S4FailureKind.from(e.code));
      _diag('s4_synth_failed', {
        'semanticId': voice.semanticId,
        'kind': S4FailureKind.from(e.code),
        'code': e.code.name,
        'ms': sw.elapsedMilliseconds,
        'textLength': text.length,
      });
      rethrow;
    } catch (e) {
      metrics.requests++;
      metrics.failures++;
      metrics.lastRequestMs = sw.elapsedMilliseconds;
      final ex = EdgeTtsException(
          EdgeTtsErrorCode.protocol, 'S4 语音合成失败：$e',
          cause: e);
      _recordFailure(voice.semanticId, ex.message,
          kind: S4FailureKind.synthesis);
      _diag('s4_synth_failed', {
        'semanticId': voice.semanticId,
        'kind': S4FailureKind.synthesis,
        'ms': sw.elapsedMilliseconds,
        'textLength': text.length,
      });
      throw ex;
    }
  }

  /// 合成到指定文件（磨耳朵逐句缓存 / 任意文本落盘）。失败返回 false。
  Future<bool> synthesizeToFile(
    DevS4Voice voice,
    String text,
    String fullPath, {
    double rateFactor = 1.0,
  }) async {
    try {
      final src = await ensureAudioFile(voice, text, rateFactor: rateFactor);
      final out = File(fullPath);
      await out.parent.create(recursive: true);
      await src.copy(fullPath);
      return true;
    } on EdgeTtsException {
      return false;
    } catch (e) {
      _recordFailure(voice.semanticId, 'S4 音频写入失败：$e');
      return false;
    }
  }

  /// 预合成下一句：命中缓存立即返回，未命中则只发一次请求并写缓存。
  ///
  /// 失败不抛到调用方（预取是尽力而为），但会记录明确原因供当前句失败时展示；
  /// 绝不改变用户音色选择，也不启动播放。
  Future<void> prefetch(
    DevS4Voice voice,
    String text, {
    double rateFactor = 1.0,
  }) async {
    try {
      await ensureAudioFile(voice, text, rateFactor: rateFactor);
    } on EdgeTtsException catch (_) {
      // 由当前句的正式发声路径负责提示；预取本身不打断播放。
    }
  }

  /// 开始播放（不等待结束）。失败返回 false，原因见 [errorFor]。
  Future<bool> speak(
    DevS4Voice voice,
    String text, {
    double rateFactor = 1.0,
  }) async {
    try {
      await stop();
      final file = await ensureAudioFile(voice, text, rateFactor: rateFactor);
      return await _play(voice, file, wait: false, textLength: text.length);
    } on EdgeTtsException {
      return false;
    }
  }

  /// 顺序朗读：播放到本句结束才返回；失败/超时/被打断返回 false。
  Future<bool> speakAndWait(
    DevS4Voice voice,
    String text, {
    double rateFactor = 1.0,
  }) async {
    try {
      await stop();
      final file = await ensureAudioFile(voice, text, rateFactor: rateFactor);
      return await _play(voice, file, wait: true, textLength: text.length);
    } on EdgeTtsException {
      return false;
    }
  }

  /// 等待上一个 load 结束。返回 false 表示本次已被更新的播放取代，应放弃。
  Future<bool> _awaitLoadTurn(int token) async {
    final previous = _loadGate;
    if (previous != null && !previous.isCompleted) {
      _diag('s4_load_wait', {
        'token': token,
        'reason': 'previous_load_in_flight',
      });
      await previous.future;
    }
    // 等待期间若有新的 stop/play 递增了 token，本次已被取代。
    return token == _token;
  }

  Future<bool> _play(
    DevS4Voice voice,
    File file, {
    required bool wait,
    required int textLength,
  }) async {
    final out = _output ??= _outputFactory();
    final token = ++_token;

    // 串行化：同一时刻只允许一个 setFilePath/load 在飞。旧 load 未完成时，
    // 新的 speak 会先 stop()（token++），此处直接放弃，不再叠加 load，
    // 从源头消除 just_audio 的 'Loading interrupted'（见 just_audio.dart:995）。
    if (!await _awaitLoadTurn(token)) {
      _diag('s4_play_superseded', {
        'token': token,
        'semanticId': voice.semanticId,
        'stage': 'before_load',
      });
      return false;
    }

    await _doneSub?.cancel();
    final done = Completer<bool>();
    _pending = done;
    _doneSub = out.onCompleted.listen((_) {
      if (!done.isCompleted) done.complete(true);
    });

    final gate = Completer<void>();
    _loadGate = gate;
    _diag('s4_load_start', {
      'token': token,
      'semanticId': voice.semanticId,
      'textLength': textLength,
    });
    try {
      await out.load(file.path);
    } catch (e) {
      gate.complete();
      if (token != _token) {
        // 被新播放/stop 取代导致的中断：这是正常并发收敛，不是故障，
        // 不应记入错误、不应给用户弹「播放失败」。
        _diag('s4_load_interrupted', {
          'token': token,
          'semanticId': voice.semanticId,
          'superseded': true,
          'error': '$e',
        });
        if (!done.isCompleted) done.complete(false);
        return false;
      }
      if (!done.isCompleted) done.complete(false);
      _recordFailure(voice.semanticId, 'S4 音色播放失败：$e',
          kind: S4FailureKind.load);
      _diag('s4_load_failed', {
        'token': token,
        'semanticId': voice.semanticId,
        'error': '$e',
      });
      return false;
    }
    gate.complete();

    if (token != _token) {
      // load 完成后、play 前被取代：丢弃本次播放。
      _diag('s4_play_superseded', {
        'token': token,
        'semanticId': voice.semanticId,
        'stage': 'after_load',
      });
      return false;
    }

    unawaited(out.play().catchError((Object e) {
      if (token != _token) return;
      if (!done.isCompleted) done.complete(false);
      _recordFailure(voice.semanticId, 'S4 音色播放失败：$e',
          kind: S4FailureKind.interrupted);
      _diag('s4_play_failed', {
        'token': token,
        'semanticId': voice.semanticId,
        'error': '$e',
      });
    }));
    _diag('s4_play_started', {
      'token': token,
      'semanticId': voice.semanticId,
      'wait': wait,
    });

    if (!wait) return true;
    final timeout =
        Duration(milliseconds: (12000 + textLength * 120).clamp(15000, 45000));
    var ok = false;
    try {
      ok = await done.future.timeout(timeout);
    } on TimeoutException {
      ok = false;
    }
    if (token != _token) return false;
    if (!ok) {
      if (_errors[voice.semanticId] == null) {
        _recordFailure(voice.semanticId, 'S4 音色播放超时，请检查网络后重试',
            kind: S4FailureKind.timeout);
      }
      await stop();
    }
    return ok;
  }

  /// 停止当前播放与等待（被打断的顺序朗读返回 false）。
  Future<void> stop() async {
    final before = _token;
    _token++;
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    await _doneSub?.cancel();
    _doneSub = null;
    try {
      await _output?.stop();
    } catch (_) {}
    _diag('s4_stop', {
      'tokenFrom': before,
      'tokenTo': _token,
      'hadPending': pending != null,
    });
  }

  Future<void> dispose() async {
    await stop();
    await _doneSub?.cancel();
    try {
      await _output?.dispose();
    } catch (_) {}
    _output = null;
  }
}

/// 统一语音后端装饰器：dev 能力开启且语义位命中 S4 映射时走 S4 在线服务，
/// 其余情况原样委托 [LegacyVoiceBackend]。
///
/// 红线：S4 失败时直接返回显式错误，**绝不**回落到系统 TTS / Piper。
class S4DevVoiceBackend implements UnifiedVoiceBackend {
  S4DevVoiceBackend({
    required UnifiedVoiceBackend legacy,
    required S4VoiceService s4,
    bool Function()? enabled,
  })  : _legacy = legacy,
        _s4 = s4,
        _enabled = enabled ?? (() => devVoiceTestActive);

  final UnifiedVoiceBackend _legacy;
  final S4VoiceService _s4;
  final bool Function() _enabled;

  DevS4Voice? _target(String semanticVoiceKey) {
    if (!_enabled()) return null;
    const prefix = 'semantic:';
    if (!semanticVoiceKey.startsWith(prefix)) return null;
    return devS4VoiceFor(semanticVoiceKey.substring(prefix.length));
  }

  double _rate(double? rateFactor) =>
      (rateFactor != null && rateFactor.isFinite && rateFactor > 0)
          ? rateFactor
          : 1.0;

  UnifiedVoiceResult _fail(
    DevS4Voice target,
    String semanticVoiceKey,
    String fallbackMessage,
  ) {
    return UnifiedVoiceResult.failure(
      UnifiedVoiceErrorCode.backendFailure,
      message: _s4.errorFor(target.semanticId) ?? fallbackMessage,
      semanticVoiceKey: semanticVoiceKey,
      engine: kS4DevEngine,
      failureKind: _s4.failureKindFor(target.semanticId),
    );
  }

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final target = _target(semanticVoiceKey);
    if (target == null) {
      return _legacy.speak(text,
          binding: binding,
          semanticVoiceKey: semanticVoiceKey,
          rateFactor: rateFactor);
    }
    try {
      final ok = await _s4.speak(target, text,
          rateFactor: _rate(rateFactor));
      if (ok) {
        return UnifiedVoiceResult(
          ok: true,
          semanticVoiceKey: semanticVoiceKey,
          engine: kS4DevEngine,
        );
      }
      return _fail(target, semanticVoiceKey,
          '${target.displayName} 播放失败，请检查网络后重试');
    } on EdgeTtsException catch (e) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendFailure,
        message: e.message,
        semanticVoiceKey: semanticVoiceKey,
        engine: kS4DevEngine,
        failureKind: S4FailureKind.from(e.code),
      );
    }
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final target = _target(semanticVoiceKey);
    if (target == null) {
      return _legacy.speakAndWait(text,
          binding: binding,
          semanticVoiceKey: semanticVoiceKey,
          rateFactor: rateFactor);
    }
    try {
      final ok = await _s4.speakAndWait(target, text,
          rateFactor: _rate(rateFactor));
      if (ok) {
        return UnifiedVoiceResult(
          ok: true,
          semanticVoiceKey: semanticVoiceKey,
          engine: kS4DevEngine,
        );
      }
      return _fail(target, semanticVoiceKey,
          '${target.displayName} 朗读失败，请检查网络后重试');
    } on EdgeTtsException catch (e) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendFailure,
        message: e.message,
        semanticVoiceKey: semanticVoiceKey,
        engine: kS4DevEngine,
        failureKind: S4FailureKind.from(e.code),
      );
    }
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    final target = _target(semanticVoiceKey);
    if (target == null) {
      return _legacy.synthesizeToFile(text, fullPath,
          binding: binding,
          semanticVoiceKey: semanticVoiceKey,
          rateFactor: rateFactor);
    }
    try {
      final ok = await _s4.synthesizeToFile(target, text, fullPath,
          rateFactor: _rate(rateFactor));
      if (ok) {
        return UnifiedVoiceResult(
          ok: true,
          semanticVoiceKey: semanticVoiceKey,
          engine: kS4DevEngine,
        );
      }
      return _fail(target, semanticVoiceKey,
          '${target.displayName} 音频合成失败，请检查网络后重试');
    } on EdgeTtsException catch (e) {
      return UnifiedVoiceResult.failure(
        UnifiedVoiceErrorCode.backendFailure,
        message: e.message,
        semanticVoiceKey: semanticVoiceKey,
        engine: kS4DevEngine,
        failureKind: S4FailureKind.from(e.code),
      );
    }
  }

  @override
  Future<void> stop() async {
    await _s4.stop();
    await _legacy.stop();
  }
}

/// 设置页资源适配器：S4 在线音源（无下载，需网络，失败给明确原因）。
class S4DevVoiceResources implements DevVoiceResources {
  S4DevVoiceResources(this.service);

  final S4VoiceService service;

  @override
  bool ready(String semanticId) =>
      devS4VoiceFor(semanticId) != null && service.errorFor(semanticId) == null;

  @override
  bool downloading(String semanticId) => false;

  @override
  double? progress(String semanticId) => null;

  @override
  String? error(String semanticId) => service.errorFor(semanticId);

  @override
  Future<void> download(String semanticId, {bool retry = false}) async {
    // S4 是云端音色，没有本地下载包；不清除选择、不换声。
  }

  @override
  Future<void> activate(String semanticId) async {
    // 生效音色由全局 activeVoiceId 驱动，无需本地切换。
  }

  @override
  Future<String?> audition(String semanticId) async {
    final voice = devS4VoiceFor(semanticId);
    if (voice == null) return '当前音色没有指定的 S4 音源';
    try {
      final ok = await service.speakAndWait(voice, s4AuditionText(voice),
          rateFactor: 1.0);
      if (ok) return null;
      return service.errorFor(semanticId) ??
          '${voice.displayName} 试听失败，请检查网络后重试';
    } on EdgeTtsException catch (e) {
      return e.message;
    }
  }
}

/// 磨耳朵音频管线的 S4 音源：逐句合成 MP3 落盘（精确时间轴走 MP3 时长解析）。
class S4ListeningVoice implements ListeningVoice {
  S4ListeningVoice({required this.service, required this.voice});

  final S4VoiceService service;
  final DevS4Voice voice;

  @override
  bool get preferHd => false;

  @override
  String get fileExtension => 'mp3';

  @override
  /// 语义位 + 供应商 Voice ID 同时进键：切换音色绝不复用旧缓存。
  String get voiceKey => 'edge_s4:${voice.semanticId}:${voice.voiceId}';

  @override
  String get systemVoiceKey => voiceKey;

  @override
  Future<bool> synthesizeToFile(
    String text,
    String fullPath, {
    required bool hd,
    required double rate,
  }) {
    return service.synthesizeToFile(voice, text, fullPath,
        rateFactor: rate);
  }
}


/// 从 Provider 读取 dev S4 服务；未装配（prod / 测试未注入）时返回 null。
S4VoiceService? s4VoiceFromContext(BuildContext context) {
  try {
    return Provider.of<S4VoiceService?>(context, listen: false);
  } catch (_) {
    return null;
  }
}
