// 运行期环境实证（文件名故意不以 _test.dart 结尾，不被全量测试收集）。
//
// 只有显式指定本文件路径并注入 --dart-define 时才执行，用于证明：
// - dev + CS_DEV_VOICE=true → 音色能力开、商业测试解锁仍关；
// - prod + CS_DEV_VOICE=true → 音色能力恒关（编译期注入无效）。
import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/voice/dev_voice_test.dart';

void main() {
  test('CS_DEV_VOICE 运行期隔离实证', () {
    if (AppEnvConfig.isDev) {
      expect(AppEnvConfig.devVoiceTestRequested, isTrue);
      expect(AppEnvConfig.devVoiceTestEnabled, isTrue);
      expect(devVoiceTestActive, isTrue);
      // 关键：开放双音色试听不连带解锁专业版/关卡。
      expect(AppEnvConfig.testUnlockEnabled, isFalse);
      expect(AppEnvConfig.audioPackManifestUrl, isNotNull);
      // 更新源隔离：dev 只访问独立 dev 清单，不会误触发正式更新/发布链。
      final urls = AppEnvConfig.updateManifestUrls;
      expect(urls.length, 1);
      expect(urls.single.contains('chunkspoke-releases/main/dev'), isTrue);
      expect(urls.any((u) => u.contains('dukekang0124.github.io')), isFalse);
    } else {
      expect(AppEnvConfig.devVoiceTestRequested, isTrue,
          reason: '证明 define 确实注入了，下面仍必须被环境闸拦住');
      expect(AppEnvConfig.devVoiceTestEnabled, isFalse);
      expect(devVoiceTestActive, isFalse);
      expect(AppEnvConfig.testUnlockEnabled, isFalse);
      expect(AppEnvConfig.audioPackManifestUrl, isNull);
      expect(AppEnvConfig.updateManifestUrls.length, 3);
    }
  });
}
