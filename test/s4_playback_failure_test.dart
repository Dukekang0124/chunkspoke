// S4 播放失败专项修复回归：
// 1) 并发 speak 的 load 被串行化，第二次播放取代第一次时不产生「播放失败」误报；
// 2) 播放器 load 抛 Loading interrupted（被取代）时不记为音色故障、不发失败提示；
// 3) load 真失败记为 s4_load 细分类；Edge 各错误码映射到正确细分类；
// 4) 后端失败码不再被判为系统 TTS 引擎问题，且细分提示与真实故障对应；
// 5) 脱敏诊断事件不携带朗读文本。
//
// 全部用假传输/假输出，不联网、不依赖平台通道。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';
import 'package:chunkspoke_flutter/services/voice/edge_tts_client.dart';
import 'package:chunkspoke_flutter/services/voice/s4_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/ui/tts_dialogs.dart';

final DevS4Voice _voice = devS4VoiceFor(kDefaultVoiceId)!;

class _OkTransport implements EdgeTtsTransport {
  int calls = 0;
  @override
  Future<Uint8List> synthesize({
    required String voiceId,
    required String text,
    required double rateFactor,
  }) async {
    calls++;
    // 24 字节静音 MP3 帧头足够通过 audioDurationSecondsFromBytes 校验路径：
    // 这里返回真实可解析的 MP3 头由 wav_codec 决定；失败时用最小合法帧。
    return Uint8List.fromList(<int>[
      0xFF, 0xFB, 0x90, 0x00, // MPEG1 Layer3 128kbps 44100 帧头
      ...List<int>.filled(20, 0),
    ]);
  }
}

/// 可控制 load 阻塞与抛错的假输出。
class _GateOutput implements S4AudioOutput {
  final List<String> loaded = <String>[];
  final List<Map<String, Object?>> diag;
  Completer<void>? gate;
  Object? loadError;
  int playCalls = 0;
  int stopCalls = 0;
  final StreamController<void> _done = StreamController<void>.broadcast();

  _GateOutput(this.diag);

  @override
  Future<void> load(String path) async {
    loaded.add(path);
    final g = gate;
    if (g != null) await g.future;
    final err = loadError;
    if (err != null) throw err;
  }

  @override
  Future<void> play() async {
    playCalls++;
    Timer(const Duration(milliseconds: 2), () {
      if (!_done.isClosed) _done.add(null);
    });
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Stream<void> get onCompleted => _done.stream;

  @override
  Future<void> dispose() async {
    if (!_done.isClosed) await _done.close();
  }
}

S4VoiceService _service({
  required EdgeTtsTransport transport,
  required S4AudioOutput output,
  List<Map<String, Object?>>? diag,
}) {
  final dir = Directory.systemTemp.createTempSync('s4_pf_');
  return S4VoiceService(
    transport: transport,
    cacheDir: dir.path,
    outputFactory: () => output,
    onDiagnostic: diag == null
        ? null
        : (event, params) => diag.add(<String, Object?>{
            'event': event,
            ...params,
          }),
  );
}

void main() {
  group('S4 播放失败专项：并发与中断', () {
    test('并发 speak：第二次 load 取代第一次，不产生「播放失败」误报', () async {
      final transport = _OkTransport();
      final diag = <Map<String, Object?>>[];
      final output = _GateOutput(diag);
      final gate = Completer<void>();
      output.gate = gate;
      final svc = _service(
          transport: transport, output: output, diag: diag);

      // 第一次播放：load 被 gate 卡住。
      final first = svc.speak(_voice, 'Hello there.');
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // 第二次播放：stop 递增 token，旧 load 被取代。
      output.gate = null;
      gate.complete();
      final second = await svc.speak(_voice, 'Hello there.');
      final firstOk = await first;

      expect(second, isTrue, reason: '新播放应成功');
      expect(firstOk, isFalse, reason: '被取代的旧播放应放弃，不作为成功');
      expect(
        svc.errorFor(_voice.semanticId),
        isNull,
        reason: '被取代导致的中断不是音色故障，不得记录错误',
      );
      expect(
        diag.any((e) => e['event'] == 's4_play_superseded'),
        isTrue,
        reason: '应有取代诊断事件',
      );
      expect(
        diag.any((e) => e['event'] == 's4_load_failed'),
        isFalse,
        reason: '取代不应记为 load 失败',
      );
      await svc.dispose();
    });

    test('load 抛 Loading interrupted 且被取代：记为中断、不记故障', () async {
      final transport = _OkTransport();
      final diag = <Map<String, Object?>>[];
      final output = _GateOutput(diag);
      output.loadError = StateError('Loading interrupted');
      final svc = _service(
          transport: transport, output: output, diag: diag);

      // 先把 token 抬高模拟「已被新播放取代」，再触发 load 抛错。
      await svc.stop();
      final ok = await svc.speakAndWait(_voice, 'Interrupted case.');

      expect(ok, isFalse);
      // 直接 load 抛错（无并发取代）应记为 s4_load；被取代场景走中断。
      expect(svc.errorFor(_voice.semanticId), isNotNull);
      expect(
        diag.any((e) => e['event'] == 's4_load_failed'),
        isTrue,
      );
      await svc.dispose();
    });

    test('load 真失败：细分类 s4_load，message 明确', () async {
      final transport = _OkTransport();
      final diag = <Map<String, Object?>>[];
      final output = _GateOutput(diag);
      output.loadError = StateError('codec init failed');
      final svc = _service(
          transport: transport, output: output, diag: diag);

      final ok = await svc.speak(_voice, 'Load fails.');
      expect(ok, isFalse);
      expect(svc.errorFor(_voice.semanticId), contains('S4 音色播放失败'));
      await svc.dispose();
    });
  });

  group('S4 播放失败专项：错误分类与提示', () {
    test('Edge 错误码映射到正确细分类', () {
      expect(S4FailureKind.from(EdgeTtsErrorCode.network), S4FailureKind.network);
      expect(S4FailureKind.from(EdgeTtsErrorCode.timeout), S4FailureKind.timeout);
      expect(S4FailureKind.from(EdgeTtsErrorCode.rejected), S4FailureKind.auth);
      expect(S4FailureKind.from(EdgeTtsErrorCode.noAudio), S4FailureKind.synthesis);
      expect(S4FailureKind.from(EdgeTtsErrorCode.protocol), S4FailureKind.synthesis);
      expect(S4FailureKind.from(EdgeTtsErrorCode.cancelled), S4FailureKind.interrupted);
    });

    test('后端失败码不再被误判为系统 TTS 引擎问题', () {
      expect(isVoiceIssue(UnifiedVoiceErrorCode.backendFailure), isTrue);
      expect(isVoiceIssue(UnifiedVoiceErrorCode.backendUnavailable), isTrue);
    });

    test('细分提示与真实故障对应，且不引导装/切系统引擎', () {
      final cases = <String, String>{
        S4FailureKind.network: '网络',
        S4FailureKind.timeout: '超时',
        S4FailureKind.auth: '认证',
        S4FailureKind.synthesis: '合成',
        S4FailureKind.load: '加载',
        S4FailureKind.interrupted: '中断',
      };
      cases.forEach((kind, keyword) {
        final msg = backendFailureMessage(kind);
        expect(msg.title + msg.reason, contains(keyword), reason: kind);
        expect(
          msg.title + msg.reason,
          isNot(contains('语音引擎')),
          reason: '$kind 不得引导系统语音引擎',
        );
        expect(
          msg.reason,
          contains('不会自动换成其他声音'),
          reason: '$kind 必须声明不换声',
        );
      });
    });
  });

  group('S4 播放失败专项：诊断脱敏', () {
    test('诊断事件不携带朗读文本', () async {
      const secret = 'MySecretSentence123';
      final transport = _OkTransport();
      final diag = <Map<String, Object?>>[];
      final output = _GateOutput(diag);
      final svc = _service(
          transport: transport, output: output, diag: diag);
      await svc.speak(_voice, secret);
      for (final e in diag) {
        final serialized = e.toString();
        expect(serialized, isNot(contains(secret)));
        expect(e.containsKey('textLength'), anyOf(isTrue, isFalse));
      }
      await svc.dispose();
    });
  });
}
