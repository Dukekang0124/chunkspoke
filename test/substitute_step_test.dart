import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/learning_flow.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/speech.dart';
import 'package:chunkspoke_flutter/services/vosk_engine.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/steps/substitute_step.dart';

class _FakeTts implements TtsAdapter {
  @override
  Future<String?> getDefaultEngine() async => 'fake-tts';
  @override
  Future<List<String>> getEngines() async => const ['fake-tts'];
  @override
  Future<bool> isLanguageAvailable(String lang) async => lang == 'en-US';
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

/// S1-B 测试替身：让 UnifiedVoiceService.speak() 走真实委托链但落到假 backend，
/// 返回 ok 以避免触发 speakOrHint 的修复对话框，保持本测试原有断言行为。
class _OkBackend implements UnifiedVoiceBackend {
  @override
  Future<UnifiedVoiceResult> speak(
    String text, {
    required VoiceBinding? binding,
    required String semanticVoiceKey,
    double? rateFactor,
  }) async =>
      UnifiedVoiceResult(ok: true, semanticVoiceKey: semanticVoiceKey);

  @override
  Future<UnifiedVoiceResult> speakAndWait(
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

/// 项目现有范式（见 global_voice_card_test）：confirmed+active 目录 + 内存 KV。
String _voiceCatalogRaw() => jsonEncode({
      'schemaVersion': 1,
      'defaultVoiceId': 'v1_default',
      'voices': [
        {
          'id': 'v1_default',
          'label': 'V1 女声（默认）',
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

Future<UnifiedVoiceService> _unifiedVoice() async {
  final catalog = parseVoiceCatalogString(_voiceCatalogRaw());
  final kv = <String, String>{};
  final settings = VoiceSettings(
    catalog: catalog,
    readKv: (k) async => kv[k],
    writeKv: (k, v) async => kv[k] = v,
  );
  await settings.init();
  return UnifiedVoiceService(
    settings: settings,
    catalog: catalog,
    offlinePackReady: () => true,
    backend: _OkBackend(),
  );
}

class _FakeTranscriber implements Transcriber {
  _FakeTranscriber(this.text);

  final String text;

  @override
  Future<bool> init() async => true;
  @override
  bool get isReady => true;
  @override
  bool get failed => false;
  @override
  Future<VoskResult> transcribe(String wavPath, List<String> phrases) async =>
      VoskResult(text, 1.0);
  @override
  Future<VoskResult> transcribeOpen(String wavPath) => transcribe(wavPath, const []);
}

Chunk _chunk(String id, String text) =>
    Chunk.fromJson({'id': id, 'text': text, 'type': 'content', 'meaningCN': ''});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const permCh = MethodChannel('flutter.baseflow.com/permissions/methods');
  const pathCh = MethodChannel('plugins.flutter.io/path_provider');
  const recCh = MethodChannel('chunkspoke/recorder');

  setUp(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permCh, (call) async {
      switch (call.method) {
        case 'checkPermissionStatus':
          return 1; // granted
        case 'requestPermissions':
          return <int, int>{1: 1};
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(pathCh, (call) async {
      if (call.method == 'getTemporaryDirectory') return '/tmp';
      return null;
    });
    messenger.setMockMethodCallHandler(recCh, (call) async {
      if (call.method == 'stop') return '/tmp/fake.wav';
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permCh, null);
    messenger.setMockMethodCallHandler(pathCh, null);
    messenger.setMockMethodCallHandler(recCh, null);
    SpeechService.debugTranscriberOverride = null;
  });

  testWidgets('定向替换识别通过 → 进入成功态并可提交', (tester) async {
    SpeechService.debugTranscriberOverride =
        _FakeTranscriber('Good evening, everyone.');

    final chunk = _chunk('a01', 'Good morning');
    final other = _chunk('a02', 'Good evening');
    final level = Level(
      id: 'A',
      theme: 'Greetings',
      sceneImage: '',
      chunks: [chunk, other],
      sentences: [
        TargetSentence(
            id: 's1',
            text: 'Good morning, everyone.',
            meaningCN: '大家早上好',
            chunkIds: ['a01']),
      ],
    );
    final plan = buildSubstitutionPlan(
        chunk: chunk, sentence: level.sentences.first, allChunks: level.chunks);
    expect(plan.isFallback, isFalse);
    expect(plan.replacement, 'Good evening');

    int? passedWith;
    final uvs = await _unifiedVoice();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<TtsService>.value(value: TtsService(adapter: _FakeTts())),
        Provider<UnifiedVoiceService>.value(value: uvs),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SubstituteStep(
            chunk: chunk,
            level: level,
            plan: plan,
            onPass: (acc) => passedWith = acc,
            onSkip: () {},
          ),
        ),
      ),
    ));

    // 等权限与识别引擎初始化落地（真实异步 → 需要多帧）。
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('开口说这句').evaluate().isNotEmpty) break;
    }
    expect(find.text('开口说这句'), findsOneWidget);

    await tester.tap(find.text('开口说这句'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('正在录音 · 说完点停止'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    // 至少 0.4s 录音等待 + 识别。
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('替换成功，句子说完整了'), findsOneWidget);
    expect(find.text('完成替换 · 下一步'), findsOneWidget);
    expect(find.text('开口说这句'), findsNothing);

    await tester.tap(find.text('完成替换 · 下一步'));
    await tester.pump();
    expect(passedWith, 100);
  });

  testWidgets('定向替换识别不到替换词 → 保留重试入口并给友好提示', (tester) async {
    SpeechService.debugTranscriberOverride =
        _FakeTranscriber('Good morning, everyone.');

    final chunk = _chunk('a01', 'Good morning');
    final other = _chunk('a02', 'Good evening');
    final level = Level(
      id: 'A',
      theme: 'Greetings',
      sceneImage: '',
      chunks: [chunk, other],
      sentences: [
        TargetSentence(
            id: 's1',
            text: 'Good morning, everyone.',
            meaningCN: '大家早上好',
            chunkIds: ['a01']),
      ],
    );
    final plan = buildSubstitutionPlan(
        chunk: chunk, sentence: level.sentences.first, allChunks: level.chunks);

    final uvs = await _unifiedVoice();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<TtsService>.value(value: TtsService(adapter: _FakeTts())),
        Provider<UnifiedVoiceService>.value(value: uvs),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SubstituteStep(
            chunk: chunk,
            level: level,
            plan: plan,
            onPass: (_) {},
            onSkip: () {},
          ),
        ),
      ),
    ));

    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('开口说这句').evaluate().isNotEmpty) break;
    }
    await tester.tap(find.text('开口说这句'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('替换的「Good evening」还没听到'), findsOneWidget);
    expect(find.text('开口说这句'), findsOneWidget);
    expect(find.text('完成替换 · 下一步'), findsNothing);
  });

  testWidgets('ASR-233：第5步空转写 → 机器自证卡可直接确认通过', (tester) async {
    SpeechService.debugTranscriberOverride = _FakeTranscriber('');

    // 真实 IO（sqflite ffi）必须放在 runAsync 里，否则会被 fake async 挂住。
    late ProgressService progress;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      progress = ProgressService(db: AppDatabase(path: ':memory:'));
      await progress.init();
    });

    final chunk = _chunk('a01', 'Good morning');
    final other = _chunk('a02', 'Good evening');
    final level = Level(
      id: 'A',
      theme: 'Greetings',
      sceneImage: '',
      chunks: [chunk, other],
      sentences: [
        TargetSentence(
            id: 's1',
            text: 'Good morning, everyone.',
            meaningCN: '大家早上好',
            chunkIds: ['a01']),
      ],
    );
    final plan = buildSubstitutionPlan(
        chunk: chunk, sentence: level.sentences.first, allChunks: level.chunks);

    int? passedWith;
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final uvs = await _unifiedVoice();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<TtsService>.value(value: TtsService(adapter: _FakeTts())),
        Provider<ProgressService>.value(value: progress),
        Provider<UnifiedVoiceService>.value(value: uvs),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SubstituteStep(
            chunk: chunk,
            level: level,
            plan: plan,
            onPass: (acc) => passedWith = acc,
            onSkip: () {},
          ),
        ),
      ),
    ));

    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('开口说这句').evaluate().isNotEmpty) break;
    }
    await tester.tap(find.text('开口说这句'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 100));

    // 空转写 ⇒ 机器没把握：卡片是一级出口，旧的小字自评按钮不重复摊出来。
    expect(find.byKey(const Key('machineUnsureCard')), findsOneWidget);
    expect(find.text('这台机器没把握，不是给你判错'), findsOneWidget);
    expect(find.text('就是这句，算我说过（不计发音分）'), findsOneWidget);
    expect(find.text('跟着读一遍，我说对了 →'), findsNothing);
    expect(find.text('完成替换 · 下一步'), findsNothing);

    await tester.tap(find.text('就是这句，算我说过（不计发音分）'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 文案必须如实区分「机器判过」与「你自己确认」。
    expect(find.text('按你的确认通过（不计发音分）'), findsOneWidget);
    expect(find.byKey(const Key('machineUnsureCard')), findsNothing);
    await tester.tap(find.text('完成替换 · 下一步'));
    await tester.pump();
    expect(passedWith, 100);
  });
}
