import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:chunkspoke_flutter/models/content_pack.dart';
import 'package:chunkspoke_flutter/services/loaders.dart';
import 'package:chunkspoke_flutter/steps/listen_pick_step.dart';

/// 设备没有任何 TTS 引擎。
class _NoEngineTts implements TtsAdapter {
  @override
  Future<String?> getDefaultEngine() async => null;
  @override
  Future<List<String>> getEngines() async => const [];
  @override
  Future<bool> isLanguageAvailable(String lang) async => false;
  @override
  Future<bool> setLanguage(String lang) async => false;
  @override
  Future<void> setEngine(String engine) async {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<int> speak(String text) async => 0;
  @override
  Future<void> stop() async {}
}

void main() {
  testWidgets('TTS 不可用：听辨显示文本自评替代，可走完且不计听辨星',
      (tester) async {
    final chunk = Chunk.fromJson({
      'id': 'a01',
      'text': 'Good morning',
      'type': 'content',
      'meaningCN': '早上好',
    });
    final level = Level(
      id: 'A',
      theme: 'Greetings',
      sceneImage: '',
      chunks: [chunk],
      sentences: const [],
    );
    final pack = ContentPack(version: 'test', levels: [level]);

    final tts = TtsService(adapter: _NoEngineTts());
    await tts.init();
    expect(tts.available, isFalse);

    ListenPickResult? result;
    await tester.binding.setSurfaceSize(const Size(900, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<TtsService>.value(value: tts),
        Provider<ContentPack>.value(value: pack),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: ListenPickStep(
            chunk: chunk,
            level: level,
            onDone: (r) => result = r,
          ),
        ),
      ),
    ));

    expect(find.byKey(const Key('listenTtsFallback')), findsOneWidget);
    expect(find.text('这台设备暂时无法朗读英文'), findsOneWidget);
    expect(find.text('Good morning'), findsOneWidget);
    expect(find.text('早上好'), findsOneWidget);

    await tester.tap(find.byKey(const Key('listenTtsFallbackDone')));
    await tester.pump();

    expect(result, isNotNull);
    expect(result!.hits, 0);
    expect(result!.rounds, 3);
    expect(result!.star, isFalse);
  });
}
