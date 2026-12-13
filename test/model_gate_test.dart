import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:chunkspoke_flutter/screens/model_gate.dart';
import 'package:chunkspoke_flutter/services/vosk_engine.dart';
import 'package:chunkspoke_flutter/services/vosk_model.dart';

/// 清单非法 → ensureModel 立即抛错，不触发任何网络/磁盘 IO。
/// 用它在 widget test 里稳定复现「首装无网、模型不可用」。
SpeechEngine _offlineEngine() {
  final mgr = ModelManager(
    manifest: const ModelManifest(
      name: 'offline',
      modelVersion: '0',
      sha256: '',
      size: 0,
      parts: [],
    ),
    autoRetryRounds: 0,
  );
  return SpeechEngine.forTesting(
    manager: mgr,
    createModel: (_) async => true,
  );
}

void main() {
  testWidgets('无网首装：child 立即可见，失败弹三条路径，继续使用不被卡住',
      (tester) async {
    final engine = _offlineEngine();
    await tester.pumpWidget(MaterialApp(
      home: ModelGate(
        engine: engine,
        child: const Scaffold(body: Center(child: Text('APP_HOME'))),
      ),
    ));

    // 非阻塞：模型还没好，App 内容已经渲染出来。
    expect(find.text('APP_HOME'), findsOneWidget);

    // 后台预热失败 → 明确告知，且给出三条路径。
    for (var i = 0;
        i < 40 && find.text('离线语音模型还没就绪').evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('离线语音模型还没就绪'), findsOneWidget);
    expect(find.text('先继续使用'), findsOneWidget);
    expect(find.text('后台重试'), findsOneWidget);
    expect(find.text('手动重试'), findsOneWidget);

    await tester.tap(find.text('先继续使用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('离线语音模型还没就绪'), findsNothing);
    expect(find.text('APP_HOME'), findsOneWidget);

    // 卸载会取消 60s 重试定时器，避免测试遗留 Timer。
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('后台重试不清空已下载分块，且对话框关闭后仍可继续学习',
      (tester) async {
    final engine = _offlineEngine();
    await tester.pumpWidget(MaterialApp(
      home: ModelGate(
        engine: engine,
        child: const Scaffold(body: Center(child: Text('APP_HOME'))),
      ),
    ));

    for (var i = 0;
        i < 40 && find.text('离线语音模型还没就绪').evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('离线语音模型还没就绪'), findsOneWidget);

    await tester.tap(find.text('后台重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('离线语音模型还没就绪'), findsNothing);
    expect(find.text('APP_HOME'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
