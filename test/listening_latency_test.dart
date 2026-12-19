import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/listening_audio.dart';
import 'package:chunkspoke_flutter/services/listening_player.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';
import 'package:chunkspoke_flutter/services/voice/edge_tts_client.dart';
import 'package:chunkspoke_flutter/services/voice/s4_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/services/wav_codec.dart';

/// 可记录并发峰值与延迟的假音源；产出真实可解析的短 WAV。
class _TimedVoice implements ListeningVoice {
  _TimedVoice({required this.delayMs});

  final int delayMs;
  final List<String> calls = <String>[];
  var active = 0;
  var peak = 0;

  @override
  bool get preferHd => false;
  @override
  String get voiceKey => 'timed:voice';
  @override
  String get systemVoiceKey => voiceKey;
  @override
  String get fileExtension => 'wav';

  @override
  Future<bool> synthesizeToFile(String text, String fullPath,
      {required bool hd, required double rate}) async {
    calls.add(text);
    active++;
    if (active > peak) peak = active;
    try {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      const hz = 8000;
      await writeWavFile(
          File(fullPath), Float32List(hz * 200 ~/ 1000), hz);
      return true;
    } finally {
      active--;
    }
  }
}

ListeningArticle _article(List<String> texts) => ListeningArticle(
      id: 'LAT',
      title: 'latency',
      scene: 'test',
      sceneLabel: '测试',
      summaryCN: '',
      updatedAt: '',
      audioUrl: '',
      collectLimit: 8,
      sentences: [
        for (var i = 0; i < texts.length; i++)
          ListeningSentence(
            id: 's$i',
            text: texts[i],
            meaningCN: '',
            chunks: const [],
          ),
      ],
    );

List<String> _texts(int n) =>
    List<String>.generate(n, (i) => 'Latency sentence number ${i + 1}.');

class _FakeTransport implements EdgeTtsTransport {
  final List<Map<String, dynamic>> calls = <Map<String, dynamic>>[];
  Future<void> Function()? gate;

  @override
  Future<Uint8List> synthesize({
    required String voiceId,
    required String text,
    required double rateFactor,
  }) async {
    calls.add(<String, dynamic>{
      'voiceId': voiceId,
      'text': text,
      'rate': rateFactor,
    });
    await gate?.call();
    return Uint8List.fromList(List<int>.filled(256, 0xFF));
  }
}

class _NoOutput implements S4AudioOutput {
  @override
  Future<void> load(String path) async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> stop() async {}
  @override
  Stream<void> get onCompleted => const Stream<void>.empty();
  @override
  Future<void> dispose() async {}
}


class _BrokenOutput implements S4AudioOutput {
  @override
  Future<void> load(String path) async => throw StateError('player init failed');
  @override
  Future<void> play() async {}
  @override
  Future<void> stop() async {}
  @override
  Stream<void> get onCompleted => const Stream<void>.empty();
  @override
  Future<void> dispose() async {}
}

class _HangingOutput implements S4AudioOutput {
  final _ctrl = StreamController<void>();
  @override
  Future<void> load(String path) async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> stop() async {}
  @override
  Stream<void> get onCompleted => _ctrl.stream;
  @override
  Future<void> dispose() async => _ctrl.close();
}

class _FakeTtsAdapter implements TtsAdapter {
  @override
  Future<String?> getDefaultEngine() async => 'fake';
  @override
  Future<List<String>> getEngines() async => const ['fake'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => true;
  @override
  Future<bool> setLanguage(String lang) async => true;
  @override
  Future<void> setEngine(String engine) async {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<int> speak(String text) async => 1;
  @override
  Future<void> stop() async {}
}

class _GateBackend implements UnifiedVoiceBackend {
  final Completer<void> started = Completer<void>();
  final Completer<UnifiedVoiceResult> gate = Completer<UnifiedVoiceResult>();
  final List<String> spoken = <String>[];

  @override
  Future<UnifiedVoiceResult> speakAndWait(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async {
    spoken.add(text);
    if (!started.isCompleted) started.complete();
    if (spoken.length == 1) return gate.future;
    return UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);
  }

  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async =>
      UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);

  @override
  Future<UnifiedVoiceResult> synthesizeToFile(
    String text,
    String fullPath, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async =>
      UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);

  @override
  Future<void> stop() async {}
}

String _catalogRaw() => jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        {
          'id': 'v1_default',
          'label': 'V1 女声',
          'gender': 'female',
          'status': 'active',
          'license': {'status': 'confirmed'},
          'bindings': {
            'flutter_tts': {
              'engine': 'flutter_tts',
              'licenseStatus': 'confirmed',
            }
          },
        }
      ],
    });

ListeningAudioPlan _livePlan(ListeningArticle article, List<String> texts) {
  var ms = 0;
  final sentences = <ListeningSentenceAudio>[];
  final items = <ListeningPlaybackItem>[];
  for (var i = 0; i < texts.length; i++) {
    sentences.add(ListeningSentenceAudio(
      id: 's$i',
      text: texts[i],
      path: null,
      startMs: ms,
      endMs: ms + 800,
    ));
    items.add(ListeningPlaybackItem(
      kind: ListeningPlaybackKind.sentence,
      sentenceIndex: i,
      id: 's$i',
      text: texts[i],
      path: null,
      startMs: ms,
      endMs: ms + 800,
    ));
    ms += 800;
  }
  return ListeningAudioPlan(
    article: article,
    sentences: sentences,
    items: items,
    voiceKey: 'live:test',
    source: ListeningAudioSource.live,
    precise: false,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });


  group('异常场景：明确失败，不静默换声', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('voice_fault');
    });
    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('无网络：网络错误明确提示，不产出缓存，不换声', () async {
      final transport = _FakeTransport();
      // 用非法状态直接触发真实 EdgeTtsException 分类。
      transport.gate = () async {
        throw EdgeTtsException(EdgeTtsErrorCode.network,
            '无法连接 S4 语音服务（需要网络），请检查网络后重试');
      };
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      expect(await service.speak(v1, 'No network'), isFalse);
      expect(service.errorFor(kDefaultVoiceId), contains('需要网络'));
      expect(service.metrics.failures, 1);
      expect(
          await File('${dir.path}/s4/${service.cacheKeyFor(v1, 'No network', 1.0)}.mp3')
              .exists(),
          isFalse);
    });

    test('Edge 拒绝（403 / 令牌失效）：明确提示检查时间，不静默换声', () async {
      final transport = _FakeTransport();
      transport.gate = () async {
        throw EdgeTtsException(EdgeTtsErrorCode.rejected,
            'S4 语音服务拒绝连接（403），请检查设备时间后重试');
      };
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      expect(await service.speak(v1, 'Rejected'), isFalse);
      expect(service.errorFor(kDefaultVoiceId), contains('403'));
      expect(await service.speakAndWait(v1, 'Rejected'), isFalse);
      expect(transport.calls.length, 2, reason: '失败不写缓存，第二次仍正式请求');
    });

    test('合成超时：明确提示网络/超时，保留用户音色', () async {
      final transport = _FakeTransport();
      transport.gate = () async {
        throw EdgeTtsException(
            EdgeTtsErrorCode.timeout, 'S4 语音服务响应超时，请检查网络后重试');
      };
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      expect(await service.speak(v1, 'Timeout'), isFalse);
      expect(service.errorFor(kDefaultVoiceId), contains('超时'));
    });

    test('缓存文件损坏：校验失败后删除并重新合成', () async {
      final transport = _FakeTransport();
      final cache = '${dir.path}/s4';
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final key = S4VoiceService(
        transport: transport,
        cacheDir: cache,
        outputFactory: () => _NoOutput(),
      ).cacheKeyFor(v1, 'Cached', 1.0);
      await Directory(cache).create(recursive: true);
      await File('$cache/$key.mp3').writeAsBytes(Uint8List.fromList(
          List<int>.filled(64, 0x00)));

      final service = S4VoiceService(
        transport: transport,
        cacheDir: cache,
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);
      await service.ensureAudioFile(v1, 'Cached');
      expect(transport.calls.length, 1, reason: '损坏缓存不得直接复用');
    });

    test('播放器初始化失败：明确报错，不切到系统 TTS/Piper', () async {
      final transport = _FakeTransport();
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _BrokenOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      expect(await service.speak(v1, 'Broken player'), isFalse);
      expect(service.errorFor(kDefaultVoiceId), contains('播放失败'));
      expect(transport.calls.length, 1);
    });

    test('用户连续操作：stop 打断待完成的顺序朗读，返回 false 且不再等待', () async {
      final transport = _FakeTransport();
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _HangingOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final pending = service.speakAndWait(v1, 'Long sentence');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await service.stop();
      expect(await pending, isFalse);
    });
  });

  group('磨耳朵延迟指标（真实调用链 + 假网络）', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('listen_latency');
    });
    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Future<ListeningAudioPipeline> makePipeline(int concurrency) async =>
        ListeningAudioPipeline(
          cacheDir: () async => dir,
          clock: () => DateTime(2026, 12, 18, 9),
          maxConcurrency: concurrency,
        );

    test('10 句：并发调度峰值 >1，耗时显著低于串行，且顺序不变', () async {
      final texts = _texts(10);
      final serialVoice = _TimedVoice(delayMs: 40);
      final serial = await makePipeline(1);
      final swSerial = Stopwatch()..start();
      final a = await serial.prepare(_article(texts), serialVoice);
      final serialMs = swSerial.elapsedMilliseconds;
      expect(a.sentences.map((s) => s.text), texts);
      expect(serialVoice.peak, 1);

      final dir2 = await Directory.systemTemp.createTemp('listen_latency_parallel');
      addTearDown(() async {
        if (await dir2.exists()) await dir2.delete(recursive: true);
      });
      final parallelVoice = _TimedVoice(delayMs: 40);
      final parallel = ListeningAudioPipeline(
        cacheDir: () async => dir2,
        clock: () => DateTime(2026, 12, 18, 9),
        maxConcurrency: 3,
      );
      final swParallel = Stopwatch()..start();
      final b = await parallel.prepare(_article(texts), parallelVoice);
      final parallelMs = swParallel.elapsedMilliseconds;

      expect(b.sentences.map((s) => s.text), texts);
      expect(parallelVoice.peak, greaterThan(1));
      expect(parallel.metrics.peakConcurrency, greaterThan(1));
      expect(parallelMs, lessThan(serialMs),
          reason: '并发应快于串行：$parallelMs vs $serialMs');
    });

    test('10 句再播：缓存命中率 100%，无重复合成、无额外网络请求', () async {
      final texts = _texts(10);
      final voice = _TimedVoice(delayMs: 10);
      final pipeline = await makePipeline(3);
      final first = await pipeline.prepare(_article(texts), voice);
      expect(first.synthesized, 10);
      expect(voice.calls.length, 10);

      final before = voice.calls.length;
      final second = await pipeline.prepare(_article(texts), voice);
      expect(second.reused, 10);
      expect(voice.calls.length, before);
      expect(pipeline.metrics.cacheHitRate, 1.0);
      expect(pipeline.metrics.duplicateRequests, 0);
    });

    test('30 句连续播放准备：全部成功且时间轴严格递增', () async {
      final texts = _texts(30);
      final voice = _TimedVoice(delayMs: 5);
      final pipeline = await makePipeline(3);
      final plan = await pipeline.prepare(_article(texts), voice);
      expect(plan.sentences.length, 30);
      expect(voice.calls.length, 30);
      for (var i = 1; i < plan.sentences.length; i++) {
        expect(plan.sentences[i].startMs,
            greaterThanOrEqualTo(plan.sentences[i - 1].endMs));
      }
    });

    test('同文重复句：只合成一次，重复请求被计数且每个句位都有音频文件', () async {
      final voice = _TimedVoice(delayMs: 10);
      final pipeline = await makePipeline(3);
      final plan = await pipeline.prepare(
          _article(['Same.', 'Same.', 'Same.']), voice);
      expect(voice.calls.length, 1);
      expect(pipeline.metrics.duplicateRequests, 2);
      expect(plan.sentences.length, 3);
      for (final s in plan.sentences) {
        expect(await File(s.path!).exists(), isTrue);
      }
    });

    test('音色/倍率切换后缓存键不同，绝不复用旧音源缓存', () async {
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final v3 = devS4VoiceFor(kV3VoiceId)!;
      final transport = _FakeTransport();
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);

      final f1 = await service.ensureAudioFile(v1, 'Hello');
      expect(transport.calls.length, 1);
      final again = await service.ensureAudioFile(v1, 'Hello');
      expect(again.path, f1.path);
      expect(transport.calls.length, 1);

      final f3 = await service.ensureAudioFile(v3, 'Hello');
      expect(f3.path, isNot(f1.path));
      expect(transport.calls.length, 2);
      expect(transport.calls.last['voiceId'], v3.voiceId);

      final slow = await service.ensureAudioFile(v1, 'Hello', rateFactor: 0.75);
      expect(slow.path, isNot(f1.path));
      expect(transport.calls.length, 3);
      expect(transport.calls.last['rate'], 0.75);

      // 即使两个语义位未来绑定同一 Voice ID，语义位仍进键。
      final clone = DevS4Voice(
        semanticId: 'fake_semantic_b',
        displayName: 'clone',
        sourceName: 'clone',
        gender: v1.gender,
        voiceId: v1.voiceId,
        sampleSha256: v1.sampleSha256,
        provenance: v1.provenance,
      );
      expect(service.cacheKeyFor(clone, 'Hello', 1.0),
          isNot(service.cacheKeyFor(v1, 'Hello', 1.0)));
    });

    test('S4 并发预取同文本：实际只发一次请求，后来者共享 Future', () async {
      final transport = _FakeTransport();
      final gate = Completer<void>();
      transport.gate = () => gate.future;
      final service = S4VoiceService(
        transport: transport,
        cacheDir: '${dir.path}/s4',
        outputFactory: () => _NoOutput(),
      );
      addTearDown(service.dispose);
      final v1 = devS4VoiceFor(kDefaultVoiceId)!;
      final a = service.ensureAudioFile(v1, 'Same text');
      // 等第一个请求真正进入 transport 后再发第二个。
      await Future<void>.delayed(const Duration(milliseconds: 1));
      final b = service.ensureAudioFile(v1, 'Same text');
      await Future<void>.delayed(const Duration(milliseconds: 1));
      expect(transport.calls.length, 1);
      gate.complete();
      final files = await Future.wait(<Future<File>>[a, b]);
      expect(files.first.path, files.last.path);
      expect(service.metrics.collisions, greaterThanOrEqualTo(1));
      expect(service.metrics.requests, 1);
    });

    test('实时主循环：当前句播放中预取下一句，不改变当前发声顺序', () async {
      final progress = ProgressService(db: AppDatabase(path: ':memory:'));
      await progress.init();
      final tts = TtsService(adapter: _FakeTtsAdapter());
      await tts.init();

      final catalog = parseVoiceCatalogString(_catalogRaw());
      final kv = <String, String>{};
      final settings = VoiceSettings(
        catalog: catalog,
        readKv: (k) async => kv[k],
        writeKv: (k, v) async => kv[k] = v,
      );
      await settings.init();
      final backend = _GateBackend();
      final voice = UnifiedVoiceService(
        settings: settings,
        catalog: catalog,
        offlinePackReady: () => true,
        backend: backend,
      );
      final article = _article(['First.', 'Second.', 'Third.']);
      final prefetched = <String>[];
      final controller = ListeningPlayerController(
        progress: progress,
        tts: tts,
        article: article,
        unifiedVoice: voice,
        prefetchNext: (text, rate) async {
          prefetched.add(text);
        },
      );
      controller.plan = _livePlan(article, ['First.', 'Second.', 'Third.']);
      controller.phase = ListeningPlayerPhase.ready;

      final playing = controller.togglePlay();
      await backend.started.future;
      expect(backend.spoken, ['First.']);
      expect(prefetched, ['Second.'],
          reason: '下一句必须在当前句仍播放时就已开始预取');

      backend.gate.complete(
          const UnifiedVoiceResult(ok: true, semanticVoiceKey: 'semantic:v1_default'));
      await playing;
      expect(backend.spoken, ['First.', 'Second.', 'Third.']);
      expect(prefetched, ['Second.', 'Third.']);
    });
  });
}
