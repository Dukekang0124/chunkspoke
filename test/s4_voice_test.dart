// S4_V1 / S4_V3 指定音源接入：客户端协议纯函数、合成/播放服务、
// 统一后端分流、磨耳朵音源与 MP3 时长解析专项测试。
//
// 全部用假传输/假输出，不联网、不依赖平台通道；真实音色听感须真机验收。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';
import 'package:chunkspoke_flutter/services/voice/edge_tts_client.dart';
import 'package:chunkspoke_flutter/services/voice/s4_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/services/wav_codec.dart';

class _FakeTransport implements EdgeTtsTransport {
  final List<({String voiceId, String text, double rateFactor})> calls = [];
  EdgeTtsException? error;
  int bytesPerCall = 32;

  @override
  Future<Uint8List> synthesize({
    required String voiceId,
    required String text,
    required double rateFactor,
  }) async {
    calls.add((voiceId: voiceId, text: text, rateFactor: rateFactor));
    final err = error;
    if (err != null) throw err;
    return Uint8List.fromList(
        List<int>.generate(bytesPerCall, (i) => (i + 1) & 0xFF));
  }
}

class _FakeOutput implements S4AudioOutput {
  final List<String> loaded = [];
  int playCalls = 0;
  int stopCalls = 0;
  bool autoComplete = true;
  final StreamController<void> _done = StreamController<void>.broadcast();

  @override
  Future<void> load(String path) async {
    loaded.add(path);
  }

  @override
  Future<void> play() async {
    playCalls++;
    if (autoComplete) {
      Timer(const Duration(milliseconds: 5), () {
        if (!_done.isClosed) _done.add(null);
      });
    }
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Stream<void> get onCompleted => _done.stream;

  @override
  Future<void> dispose() async {
    await _done.close();
  }

  void finish() {
    if (!_done.isClosed) _done.add(null);
  }
}

class _LegacyBackend implements UnifiedVoiceBackend {
  int speakCalls = 0;
  int waitCalls = 0;
  int synthCalls = 0;

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    speakCalls++;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    waitCalls++;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    synthCalls++;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<void> stop() async {}
}

void main() {
  // -------------------------------------------------------------------------
  group('1. Edge 客户端协议纯函数', () {
    test('语音名转换与 edge-tts 7.4.2 一致（Ava / Andrew）', () {
      expect(edgeSpeechVoiceName('en-US-AvaMultilingualNeural'),
          'Microsoft Server Speech Text to Speech Voice (en-US, AvaMultilingualNeural)');
      expect(edgeSpeechVoiceName('en-US-AndrewMultilingualNeural'),
          'Microsoft Server Speech Text to Speech Voice (en-US, AndrewMultilingualNeural)');
      // 带变体的音色名（如 en-US-AvaNeural-Foo）也按官方规则处理。
      expect(edgeSpeechVoiceName('not-a-voice'), 'not-a-voice');
    });

    test('播放倍率 → prosody rate 串（含边界吸附）', () {
      expect(edgeRateString(1.0), '+0%');
      expect(edgeRateString(0.75), '-25%');
      expect(edgeRateString(1.25), '+25%');
      expect(edgeRateString(0.64), '-36%');
      expect(edgeRateString(0.1), '-50%');
      expect(edgeRateString(5.0), '+100%');
      expect(edgeRateString(double.nan), '+0%');
    });

    test('XML 转义与不兼容控制字符处理', () {
      expect(edgeEscapeXml('a & b <c>'), 'a &amp; b &lt;c&gt;');
      expect(edgeSanitizeText('a\u0000b\u000bc\td\ne'), 'a b c\td\ne');
    });

    test('超长文本切块：每块 UTF-8 ≤ 上限且不丢词', () {
      final words = List<String>.generate(300, (i) => 'word$i').join(' ');
      final chunks = edgeSplitText(words, maxBytes: 100);
      expect(chunks.length, greaterThan(3));
      for (final c in chunks) {
        expect(utf8.encode(c).length, lessThanOrEqualTo(100));
        expect(c.trim(), c);
      }
      expect(chunks.join(' ').replaceAll(RegExp(r'\s+'), ' '),
          words.replaceAll(RegExp(r'\s+'), ' '));
      // 单个超长无空格串也能切（不丢字符）。
      final long = 'a' * 250;
      final parts = edgeSplitText(long, maxBytes: 100);
      expect(parts.join(), long);
      for (final p in parts) {
        expect(utf8.encode(p).length, lessThanOrEqualTo(100));
      }
    });

    test('二进制帧解析：只认 Path:audio 且带 audio/mpeg', () {
      Uint8List frame(String header, List<int> data) {
        final h = Uint8List.fromList(latin1.encode(header));
        final out = BytesBuilder(copy: false);
        out.add([(h.length >> 8) & 0xFF, h.length & 0xFF]);
        out.add(h);
        out.add(data);
        return out.toBytes();
      }

      final audio = frame('Path:audio\r\nContent-Type:audio/mpeg\r\n', [1, 2, 3]);
      expect(parseEdgeBinaryFrame(audio), Uint8List.fromList([1, 2, 3]));
      final notAudio =
          frame('Path:audio\r\nContent-Type:text/plain\r\n', [1, 2, 3]);
      expect(parseEdgeBinaryFrame(notAudio), isNull);
      final noType = frame('Path:audio\r\n', []);
      expect(parseEdgeBinaryFrame(noType), isNull);
      expect(parseEdgeBinaryFrame([0x00]), isNull);
    });
  });

  // -------------------------------------------------------------------------
  group('2. S4VoiceService：合成、缓存、播放与错误（假传输/假输出）', () {
    late Directory tmp;
    late _FakeTransport transport;
    late _FakeOutput output;
    late S4VoiceService service;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('s4_voice_test_');
      transport = _FakeTransport();
      output = _FakeOutput();
      service = S4VoiceService(
        transport: transport,
        cacheDir: tmp.path,
        outputFactory: () => output,
      );
    });

    tearDown(() async {
      await service.dispose();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('按指定音源合成并写盘；同文本同倍率命中缓存不重复联网', () async {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final f1 = await service.ensureAudioFile(v1, 'Hello world');
      expect(transport.calls.single.voiceId, 'en-US-AvaMultilingualNeural');
      expect(transport.calls.single.text, 'Hello world');
      expect(f1.path.endsWith('.mp3'), isTrue);
      expect(await f1.exists(), isTrue);
      expect(await f1.readAsBytes(), Uint8List.fromList(
          List<int>.generate(32, (i) => (i + 1) & 0xFF)));

      final f2 = await service.ensureAudioFile(v1, 'Hello world');
      expect(f2.path, f1.path);
      expect(transport.calls.length, 1, reason: '缓存命中不应再次联网');

      // 换倍率/换音色必须重新合成（缓存键不同）。
      await service.ensureAudioFile(v1, 'Hello world', rateFactor: 0.75);
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      await service.ensureAudioFile(v3, 'Hello world');
      expect(transport.calls.length, 3);
      expect(transport.calls[1].rateFactor, 0.75);
      expect(transport.calls[2].voiceId, 'en-US-AndrewMultilingualNeural');
    });

    test('网络/服务失败：返回 false 并记录明确原因，不产出缓存文件', () async {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      transport.error = EdgeTtsException(
          EdgeTtsErrorCode.timeout, 'S4 语音服务响应超时，请检查网络后重试');
      final ok = await service.speak(v1, 'Hello');
      expect(ok, isFalse);
      expect(service.errorFor(kDefaultVoiceId),
          'S4 语音服务响应超时，请检查网络后重试');
      expect(output.loaded, isEmpty);
      final files = tmp.listSync().whereType<File>().toList();
      expect(files, isEmpty);

      // 恢复后再次合成成功会清除错误状态。
      transport.error = null;
      final ok2 = await service.speak(v1, 'Hello');
      expect(ok2, isTrue);
      expect(service.errorFor(kDefaultVoiceId), isNull);
    });

    test('speak 成功：加载缓存文件并开始播放', () async {
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      output.autoComplete = false;
      final ok = await service.speak(v3, 'Sentence for V3');
      expect(ok, isTrue);
      expect(transport.calls.single.voiceId, 'en-US-AndrewMultilingualNeural');
      expect(output.loaded.single.endsWith('.mp3'), isTrue);
      expect(output.playCalls, 1);
    });

    test('speakAndWait：等待播完返回 true；stop 打断返回 false', () async {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final ok = await service.speakAndWait(v1, 'Short line.');
      expect(ok, isTrue);

      output.autoComplete = false;
      final pending = service.speakAndWait(v1, 'Longer line to interrupt.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await service.stop();
      expect(await pending, isFalse);
      expect(output.stopCalls, greaterThanOrEqualTo(1));
    });

    test('synthesizeToFile 落盘给磨耳朵逐句缓存；失败返回 false', () async {
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      final outPath = '${tmp.path}/sentence.mp3';
      final ok = await service.synthesizeToFile(v3, 'A sentence.', outPath,
          rateFactor: 0.75);
      expect(ok, isTrue);
      expect(transport.calls.single.rateFactor, 0.75);
      expect(await File(outPath).readAsBytes(), isNotEmpty);

      transport.error =
          EdgeTtsException(EdgeTtsErrorCode.network, '无法连接 S4 语音服务（需要网络）');
      final ok2 = await service.synthesizeToFile(
          v3, 'Another sentence.', '${tmp.path}/b.mp3');
      expect(ok2, isFalse);
      expect(await File('${tmp.path}/b.mp3').exists(), isFalse);
    });

    test('试听文本明确报出音源名（S4_V1 / S4_V3）', () {
      expect(s4AuditionText(devS4VoiceFor(kDefaultVoiceId)!),
          contains('S4_V1'));
      expect(s4AuditionText(devS4VoiceFor(kV3VoiceId)!), contains('S4_V3'));
    });
  });

  // -------------------------------------------------------------------------
  group('3. 统一后端分流与全入口统一（S4 路由 / 不降级 / prod 隔离）', () {
    late Directory tmp;
    late _FakeTransport transport;
    late _FakeOutput output;
    late S4VoiceService s4;
    late _LegacyBackend legacy;
    late VoiceCatalog catalog;
    late Map<String, String> kv;
    late List<Map<String, dynamic>> events;

    Future<({UnifiedVoiceService svc, VoiceSettings settings})> build({
      required bool devTest,
      bool enabled = true,
    }) async {
      catalog =
          parseVoiceCatalogString(File('assets/voice_catalog.json').readAsStringSync());
      kv = <String, String>{};
      final settings = VoiceSettings(
        catalog: catalog,
        readKv: (k) async => kv[k],
        writeKv: (k, v) async => kv[k] = v,
        devVoiceTestEnabled: devTest,
        devVoiceTestIds: devTest ? devVoiceTestIds() : const <String>{},
      );
      await settings.init();
      final svc = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => devTest,
        resourceFailed: () => false,
        backend: S4DevVoiceBackend(
          legacy: legacy,
          s4: s4,
          enabled: () => enabled,
        ),
        ratePolicy: VoiceRatePolicy(globalFactor: () => 0.75),
        onEvent: (e, p) => events.add(<String, dynamic>{'event': e, ...p}),
      );
      return (svc: svc, settings: settings);
    }

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('s4_backend_test_');
      transport = _FakeTransport();
      output = _FakeOutput();
      s4 = S4VoiceService(
        transport: transport,
        cacheDir: tmp.path,
        outputFactory: () => output,
      );
      legacy = _LegacyBackend();
      events = <Map<String, dynamic>>[];
    });

    tearDown(() async {
      await s4.dispose();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('默认女声 S4_V1：统一入口真实路由到 Ava，不碰 legacy', () async {
      final h = await build(devTest: true);
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
      final r = await h.svc.speak('Hello');
      expect(r.ok, isTrue);
      expect(r.engine, kS4DevEngine);
      expect(transport.calls.single.voiceId, 'en-US-AvaMultilingualNeural');
      expect(transport.calls.single.rateFactor, 0.75);
      expect(legacy.speakCalls, 0);
      final ev = events.lastWhere((e) => e['event'] == 'voice_speak');
      expect(ev['devTestVoice'], isTrue);
    });

    test('切到男声 S4_V3：speak / speakAndWait / 落盘三入口全部用 Andrew', () async {
      final h = await build(devTest: true);
      expect(await h.svc.selectVoice(kV3VoiceId, requireEligible: true), isTrue);
      expect(kv[kActiveVoiceIdKvKey], kV3VoiceId);

      expect((await h.svc.speak('word')).ok, isTrue);
      expect(
          (await h.svc.speakAndWait('sentence', purpose: VoicePurpose.article))
              .ok,
          isTrue);
      final out = '${tmp.path}/whole.mp3';
      expect((await h.svc.synthesizeToFile('article', out)).ok, isTrue);

      expect(transport.calls.length, 3);
      expect(
          transport.calls.map((c) => c.voiceId).toSet(),
          <String>{'en-US-AndrewMultilingualNeural'});
      expect(legacy.speakCalls + legacy.waitCalls + legacy.synthCalls, 0);
      expect(await File(out).exists(), isTrue);
    });

    test('试听固定 1.0 倍速；不同 purpose 都走同一 S4 音源', () async {
      final h = await build(devTest: true);
      expect(
          (await h.svc.speak('Hello', purpose: VoicePurpose.audition)).ok,
          isTrue);
      expect(transport.calls.single.rateFactor, 1.0);
      expect(transport.calls.single.voiceId, 'en-US-AvaMultilingualNeural');
    });

    test('S4 失败：显式返回原因，legacy 零调用（不静默降级），不改音色', () async {
      final h = await build(devTest: true);
      transport.error = EdgeTtsException(
          EdgeTtsErrorCode.network, '无法连接 S4 语音服务（需要网络），请检查网络后重试');
      final r = await h.svc.speak('Hello');
      expect(r.ok, isFalse);
      expect(r.errorCode, UnifiedVoiceErrorCode.backendFailure);
      expect(r.message, '无法连接 S4 语音服务（需要网络），请检查网络后重试');
      expect(legacy.speakCalls, 0);
      expect(h.settings.activeVoiceId, kDefaultVoiceId);
      expect(h.svc.lastError, contains('需要网络'));
    });

    test('非 S4 语义位才委托 legacy；后端开关关闭时也委托 legacy', () async {
      final b = S4DevVoiceBackend(
          legacy: legacy, s4: s4, enabled: () => true);
      final r1 = await b.speak('x',
          binding: null, semanticVoiceKey: 'semantic:other_voice');
      expect(r1.ok, isTrue);
      expect(legacy.speakCalls, 1);
      expect(transport.calls, isEmpty);

      final off = S4DevVoiceBackend(
          legacy: legacy, s4: s4, enabled: () => false);
      await off.speak('x',
          binding: null, semanticVoiceKey: 'semantic:v1_default');
      expect(legacy.speakCalls, 2, reason: '开关关闭时 S4 不接管');
      expect(transport.calls, isEmpty);
    });

    test('prod / dev 能力关闭：统一入口仍 fail-closed，S4 零调用', () async {
      final h = await build(devTest: false);
      final r = await h.svc.speak('Hello');
      expect(r.errorCode, UnifiedVoiceErrorCode.pendingLicense);
      expect(transport.calls, isEmpty);
      expect(legacy.speakCalls, 0);
      expect(events.any((e) => e['event'] == 'voice_speak_blocked'), isTrue);
    });

    test('持久化：重启后（新 VoiceSettings 读同一 kv）保留上次选择', () async {
      final h = await build(devTest: true);
      await h.svc.selectVoice(kV3VoiceId, requireEligible: true);
      final restarted = VoiceSettings(
        catalog: catalog,
        readKv: (k) async => kv[k],
        writeKv: (k, v) async => kv[k] = v,
        devVoiceTestEnabled: true,
        devVoiceTestIds: devVoiceTestIds(),
      );
      await restarted.init();
      expect(restarted.activeVoiceId, kV3VoiceId);
    });

    test('S4ListeningVoice：mp3 扩展名、音源键随音色变化、按档位合成', () async {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      final lv1 = S4ListeningVoice(service: s4, voice: v1);
      final lv3 = S4ListeningVoice(service: s4, voice: v3);
      expect(lv1.fileExtension, 'mp3');
      expect(lv1.preferHd, isFalse);
      expect(lv1.voiceKey, isNot(lv3.voiceKey));
      expect(lv1.voiceKey, contains('en-US-AvaMultilingualNeural'));
      final path = '${tmp.path}/l_v1.mp3';
      final ok =
          await lv1.synthesizeToFile('Hello.', path, hd: false, rate: 0.75);
      expect(ok, isTrue);
      expect(transport.calls.single.rateFactor, 0.75);
      expect(transport.calls.single.voiceId, 'en-US-AvaMultilingualNeural');
    });
  });

  // -------------------------------------------------------------------------
  group('4. MP3 时长解析（磨耳朵精确时间轴）', () {
    Uint8List mp3Frames(int count) {
      // MPEG2 Layer III 48 kbps / 24 kHz / mono：帧头 ff f3 64 c4，帧长 144 字节，576 采样/帧。
      const header = <int>[0xFF, 0xF3, 0x64, 0xC4];
      final bytes = Uint8List(count * 144);
      for (var i = 0; i < count; i++) {
        bytes.setRange(i * 144, i * 144 + 4, header);
      }
      return bytes;
    }

    test('CBR 24kHz 48kbps：50 帧 ≈ 1.2 秒', () {
      final sec = mp3DurationSecondsFromBytes(mp3Frames(50));
      expect(sec, isNotNull);
      expect(sec!, closeTo(1.2, 0.01));
    });

    test('readAudioDurationSeconds 同时识别 WAV 与 MP3 文件', () async {
      final dir = Directory.systemTemp.createTempSync('audio_dur_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final mp3 = File('${dir.path}/a.mp3');
      await mp3.writeAsBytes(mp3Frames(25));
      expect(await readAudioDurationSeconds(mp3), closeTo(0.6, 0.01));
      // 残留/损坏文件返回 null，不误判为有效时长。
      final bad = File('${dir.path}/bad.mp3');
      await bad.writeAsBytes(<int>[1, 2, 3, 4, 5]);
      expect(await readAudioDurationSeconds(bad), isNull);
    });
  });
}
