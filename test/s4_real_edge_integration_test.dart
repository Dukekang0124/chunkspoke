// 真实 Edge TTS 在线集成测试（需网络；默认 skip，用 --dart-define=RUN_REAL_EDGE=true 开启）。
//
// 目的：证明修复后的 S4VoiceService 在真实 Edge 在线通道下：
// 1) S4_V1 / S4_V3 真实合成成功并产出可解析 MP3；
// 2) 并发预取同文本只发一次真实请求（in-flight 去重）；
// 3) 合成失败分类正确（本测试不制造失败，仅验证成功路径与去重）。
//
// 不进常规 CI：需要外网。运行：
//   flutter test test/s4_real_edge_integration_test.dart \
//     --dart-define=RUN_REAL_EDGE=true
//
// 若本机需代理，设置 HTTP_PROXY/HTTPS_PROXY，测试通过 findProxy 注入。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';
import 'package:chunkspoke_flutter/services/voice/edge_tts_client.dart';
import 'package:chunkspoke_flutter/services/voice/s4_voice_service.dart';
import 'package:chunkspoke_flutter/services/voice/voice_catalog.dart';
import 'package:chunkspoke_flutter/services/wav_codec.dart';
import 'package:path/path.dart' as p;

const bool _runReal = bool.fromEnvironment('RUN_REAL_EDGE', defaultValue: false);

HttpClient _proxyAwareClient() {
  final c = HttpClient();
  // 用独立变量名，避免与 flutter_tester 本地 WebSocket 所需的无代理环境冲突。
  final proxy = Platform.environment['EDGE_PROXY'] ??
      Platform.environment['HTTPS_PROXY'] ??
      Platform.environment['https_proxy'] ??
      Platform.environment['HTTP_PROXY'] ??
      Platform.environment['http_proxy'];
  if (proxy != null && proxy.isNotEmpty) {
    final uri = Uri.tryParse(proxy);
    if (uri != null && uri.host.isNotEmpty) {
      // WebSocket wss 走 CONNECT；findProxy 对其同样生效。
      c.findProxy = (_) => 'PROXY ${uri.host}:${uri.port}';
    }
  }
  return c;
}

void main() {
  group('S4 真实 Edge 在线集成（需网络）', () {
    test('S4_V1/S4_V3 真实合成 + 并发去重', () async {
      final tmp = await Directory.systemTemp.createTemp('s4_real_edge_');
      final events = <String>[];
      final svc = S4VoiceService(
        transport: EdgeTtsClient(clientFactory: _proxyAwareClient),
        cacheDir: p.join(tmp.path, 'cache'),
        onDiagnostic: (e, _) => events.add(e),
      );

      for (final id in [kDefaultVoiceId, kV3VoiceId]) {
        final voice = devS4VoiceFor(id)!;
        try {
          final file = await svc.ensureAudioFile(voice, 'Good morning, everyone.');
          final bytes = await file.readAsBytes();
          final seconds = audioDurationSecondsFromBytes(bytes);
          expect(bytes.length, greaterThan(0), reason: '$id 应有音频字节');
          expect(seconds, isNotNull, reason: '$id 应产出可解析 MP3');
          // ignore: avoid_print
          print('REAL_OK id=$id voice=${voice.voiceId} bytes=${bytes.length} '
              'seconds=${seconds!.toStringAsFixed(2)}');
        } on EdgeTtsException catch (e) {
          fail('REAL_FAIL id=$id code=${e.code.name} msg=${e.message}');
        }
      }

      final before = svc.metrics.requests;
      await Future.wait([
        svc.prefetch(devS4VoiceFor(kDefaultVoiceId)!, 'Dedup probe sentence.'),
        svc.prefetch(devS4VoiceFor(kDefaultVoiceId)!, 'Dedup probe sentence.'),
        svc.prefetch(devS4VoiceFor(kDefaultVoiceId)!, 'Dedup probe sentence.'),
      ]);
      // 三次并发同文，真实请求最多 +1（其余走 in-flight 去重）。
      expect(svc.metrics.requests - before, lessThanOrEqualTo(1),
          reason: '并发同文不应重复联网');
      // ignore: avoid_print
      print('DEDUP before=$before after=${svc.metrics.requests} '
          'collisions=${svc.metrics.collisions}');
      await svc.dispose();
    }, skip: _runReal ? false : '需 --dart-define=RUN_REAL_EDGE=true');
  });
}
