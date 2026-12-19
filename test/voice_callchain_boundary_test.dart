// 阶段2-3：真实调用链边界守门（不靠正则批量替换，按业务域固化边界）。
//
// 当前目录全 pending：正式环境仍 fail-closed；dev 由 S4 指定音源测试后端提供
// 真实发声。听辨训练已按「全局语音指定音源接入」收口到统一入口
// （purpose=listeningPick + 显式倍率），不再直调旧 TTS。
// 精确 WAV 队列属固定内容音频，永久不迁为动态 TTS。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  group('阶段2-3 精确 WAV 链路不被误迁', () {
    test('磨耳朵预生成仍走 synthesizeToFile + just_audio 队列', () {
      final audio = _src('lib/services/listening_audio.dart');
      final player = _src('lib/services/listening_player.dart');
      expect(audio.contains('voice.synthesizeToFile('), isTrue,
          reason: '精确 WAV 是固定内容音频，不得改成动态 TTS');
      expect(player.contains('_player.setAudioSources('), isTrue);
      expect(player.contains('_player.play()'), isTrue);
    });

    test('UVS.synthesizeToFile 在生产业务代码仍无调用点', () {
      const productionDirs = [
        'lib/steps/',
        'lib/screens/',
        'lib/ui/',
      ];
      final hits = <String>[];
      for (final dir in productionDirs) {
        for (final entity in Directory(dir).listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final text = entity.readAsStringSync();
          if (text.contains('.synthesizeToFile(')) hits.add(entity.path);
        }
      }
      // listening_audio.dart 的 voice.synthesizeToFile 是固定内容音频，允许保留；
      // 其余业务层不得把统一服务的合成入口当动态播放用。
      expect(hits.every((p) => p.endsWith('listening_audio.dart')), isTrue,
          reason: '意外生产调用点：$hits');
    });
  });

  group('阶段2-3 F-1 磨耳朵实时主循环不回退', () {
    test('仍真实委托 UVS.speakAndWait(article)，旧 tts.speakAndWait 零命中', () {
      final src = _src('lib/services/listening_player.dart');
      expect(src.contains('voice.speakAndWait('), isTrue);
      expect(src.contains('VoicePurpose.article'), isTrue);
      expect(src.contains('tts.speakAndWait('), isFalse);
      expect(src.contains('unifiedVoice?.stop()'), isTrue);
      expect(src.contains('_speakLiveSentence('), isTrue);
    });

    test('F-1 专项测试 12 例仍在', () {
      final src = _src('test/listening_player_live_unified_test.dart');
      expect(src.contains('静态锚：实时主循环真实委托'), isTrue);
      expect(RegExp(r'\btest\(').allMatches(src).length, 12);
    });
  });

  group('阶段2-3 生产可达旧直连受控，不被批量迁移', () {
    test('听辨训练已收口到统一入口（purpose=listeningPick + 显式倍率），不再直调 speakAtRate', () {
      final src = _src('lib/steps/listen_pick_step.dart');
      expect(src.contains('speakAtRate'), isFalse,
          reason: '全局音色统一下不得绕过统一入口直调旧 TTS');
      expect(src.contains('VoicePurpose.listeningPick'), isTrue,
          reason: '听辨必须显式声明 purpose');
      expect(src.contains('voice.speak('), isTrue,
          reason: '三档变速经统一入口下发，不再直调旧 TTS');
      expect(src.contains('r.message'), isTrue,
          reason: '失败必须显式反馈，不得静默换声');
    });

    test('设置页 HD 试听/选择保留旧链（特殊场景，不是动态 TTS 业务发声）', () {
      final src = _src('lib/screens/settings.dart');
      expect(src.contains('tts.speak(HdVoiceService.kAuditionText)'), isTrue);
      expect(src.contains('hd.selectVoice('), isTrue);
    });

    test('孤立死代码未被批量改写（无 UVS 注入）', () {
      for (final f in [
        'lib/steps/learn_step.dart',
        'lib/steps/build_step.dart',
        'lib/steps/recognize_step.dart',
        'lib/steps/swap_step.dart',
        'lib/steps/say_widget.dart',
      ]) {
        final src = _src(f);
        expect(src.contains('UnifiedVoiceService'), isFalse,
            reason: '$f 是死代码，不得按正则批量收口');
      }
    });
  });

  group('阶段2-3 停止 / 暂停 / 释放边界', () {
    test('统一停止入口存在；F-1 停止仍补幂等 tts.stop 释放旧引擎句柄', () {
      final feedback = _src('lib/ui/feedback.dart');
      final player = _src('lib/services/listening_player.dart');
      expect(feedback.contains('stopUnified'), isTrue);
      expect(player.contains('await unifiedVoice?.stop();'), isTrue);
      expect(player.contains('await tts.stop();'), isTrue);
    });
  });
}
