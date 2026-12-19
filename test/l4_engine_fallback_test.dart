import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_common_ffi.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/services/database.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/services/speech.dart';
import 'package:chunkspoke_flutter/services/vosk_engine.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_backend.dart';
import 'package:chunkspoke_flutter/services/voice/unified_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/voice/voice_descriptor.dart';
import 'package:chunkspoke_flutter/services/voice/voice_settings.dart';
import 'package:chunkspoke_flutter/steps/l4_step.dart';

/// S1-B 测试替身：L4Step 内发声已走 UnifiedVoiceService（经 speakOrHint），
/// 用 ok backend 让语音调用静默成功，不触发修复对话框，保持本测试原断言不变。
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

/// 模型不可用：init 恒 false，用来复现「离线模型没下好」的跟读屏。
class _FailedTranscriber implements Transcriber {
  @override
  Future<bool> init() async => false;
  @override
  bool get isReady => false;
  @override
  bool get failed => true;
  @override
  Future<VoskResult> transcribe(String wavPath, List<String> phrases) async =>
      const VoskResult('', 0);
  @override
  Future<VoskResult> transcribeOpen(String wavPath) async =>
      const VoskResult('', 0);
}

Chunk _chunk() => Chunk.fromJson({
      'id': 'a01',
      'text': 'Good morning',
      'type': 'content',
      'meaningCN': '早上好',
    });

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
    messenger.setMockMethodCallHandler(recCh, (call) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permCh, null);
    messenger.setMockMethodCallHandler(pathCh, null);
    messenger.setMockMethodCallHandler(recCh, null);
    SpeechService.debugTranscriberOverride = null;
  });

  testWidgets('模型未就绪：跟读屏不卡转圈，可自评完成并推进', (tester) async {
    SpeechService.debugTranscriberOverride = _FailedTranscriber();

    late ProgressService progress;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      progress = ProgressService(db: AppDatabase(path: ':memory:'));
      await progress.init();
    });

    var passed = false;
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final uvs = await _unifiedVoice();

    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<TtsService>.value(value: TtsService(adapter: _FakeTts())),
        Provider<UnifiedVoiceService>.value(value: uvs),
        Provider<ProgressService>.value(value: progress),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: L4Step(
            chunk: _chunk(),
            levelId: 'A',
            theme: 'Greetings',
            targetText: 'Good morning',
            persist: false,
            onPass: () => passed = true,
            onSkip: () {},
          ),
        ),
      ),
    ));

    // 等后台 init 失败 → 给出打字 / 自评 / 跳过三条路。
    for (var i = 0;
        i < 40 && find.byKey(const Key('l4EngineFailedCard')).evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const Key('l4EngineFailedCard')), findsOneWidget);
    expect(find.text('打字作答（不计发音分）'), findsOneWidget);
    expect(find.text('跟着读，自评'), findsOneWidget);
    expect(find.text('跳过本句'), findsOneWidget);

    await tester.tap(find.text('跟着读，自评'));
    await tester.pump();
    expect(find.byKey(const Key('l4SelfEvalNoRec')), findsOneWidget);

    await tester.tap(find.text('我读了一遍（不计发音分）'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(passed, isTrue);
  });
}
