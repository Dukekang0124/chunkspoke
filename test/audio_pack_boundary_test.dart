// R-1 安全边界的静态/配置约束测试。
//
// 这些用例会进入 CI 的 `Full test (must be green)`，因此不是注释或开发约定：
// - lib/ 下一旦出现测试构造器的调用，全量测试立即红；
// - Release 运行期硬拒与 Gradle 硬闸被拆掉，也会立即红。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 扫描源码中的测试 seam 调用点。
/// 定义行（`AudioPackInstaller.forEnv(` / `PackagedListeningVoice.forEnv(`）不算调用。
List<String> findTestSeamViolations(Map<String, List<String>> sources) {
  final out = <String>[];
  final call = RegExp(r'\.forEnv\s*\(');
  for (final entry in sources.entries) {
    final isDefinitionFile = entry.key.endsWith('lib/services/audio_pack.dart');
    for (var i = 0; i < entry.value.length; i++) {
      final line = entry.value[i];
      if (!call.hasMatch(line)) continue;
      final isDefinition = isDefinitionFile &&
          (line.contains('AudioPackInstaller.forEnv(') ||
              line.contains('PackagedListeningVoice.forEnv('));
      if (!isDefinition) out.add('${entry.key}:${i + 1}: $line');
    }
  }
  return out;
}

/// 与 android/app/build.gradle.kts 中 prod release 环境硬闸等价的判定：
/// 只有 `APP_ENV=dev` 会被拒绝，其余（含缺省 / prod / 拼错）一律放行。
bool releaseEnvAllowed(String rawEnv) =>
    rawEnv.trim().toLowerCase() != 'dev';

Map<String, List<String>> readLibSources() {
  final out = <String, List<String>>{};
  final lib = Directory('lib');
  if (!lib.existsSync()) return out;
  for (final f in lib.listSync(recursive: true, followLinks: false)) {
    if (f is File && f.path.endsWith('.dart')) {
      out[f.path.replaceAll('\\', '/')] = f.readAsLinesSync();
    }
  }
  return out;
}

void main() {
  group('R-1 正式业务代码静态边界', () {
    test('lib/ 下没有测试构造器 forEnv 的调用点', () {
      final sources = readLibSources();
      expect(sources.isNotEmpty, isTrue, reason: '应能读到 lib/ 下 Dart 源码');
      final violations = findTestSeamViolations(sources);
      expect(violations, isEmpty,
          reason: '正式业务代码不得调用测试专用环境构造器：\n${violations.join('\n')}');
    });

    test('模拟正式业务代码调用测试构造器 → 静态检查失败', () {
      final violations = findTestSeamViolations({
        'lib/services/audio_pack.dart': [
          '  AudioPackInstaller.forEnv({',
        ],
        'lib/services/some_business.dart': [
          "  final i = AudioPackInstaller.forEnv(env: AppEnv.dev, enabled: true);",
        ],
      });
      expect(violations, hasLength(1),
          reason: '注入式调用必须被静态检查捕获');
      expect(violations.single, contains('lib/services/some_business.dart:1'));
    });

    test('audio_pack.dart 保留 Release 运行期硬拒（两处）', () {
      final src = File('lib/services/audio_pack.dart').readAsStringSync();
      final hits = RegExp(r'viaTestSeam && kReleaseMode').allMatches(src);
      expect(hits.length, 2,
          reason: '安装器与音色骨架都必须有 kReleaseMode 运行时边界');
      expect(src, contains("show kReleaseMode, visibleForTesting"));
      // 生产构造不经过 seam；测试构造经过 seam。
      expect(RegExp(r'viaTestSeam: false').allMatches(src).length, 2);
      expect(RegExp(r'viaTestSeam: true').allMatches(src).length, 2);
    });

    test('install() / _load() 仍保留 prod 环境硬闸', () {
      final src = File('lib/services/audio_pack.dart').readAsStringSync();
      expect(
          RegExp(r'if \(_env != AppEnv\.dev \|\| !_enabled\) return false;')
              .allMatches(src)
              .length,
          2);
    });
  });

  group('R-1 Release 构建配置约束', () {
    test('Gradle 硬闸拒绝 APP_ENV=dev、放过 APP_ENV=prod', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('APP_ENV=dev'));
      expect(gradle, contains('appEnv == "dev"'));
      expect(gradle, contains('substringAfter(\'=\')'));
      // 原 CS_TEST_UNLOCK 闸必须原样保留。
      expect(gradle, contains('prod 构建禁止 CS_TEST_UNLOCK'));
      expect(gradle, contains('startsWith("CS_TEST_UNLOCK")'));
      // 与 Gradle 判定等价的配置检查（不实际构建 APK）。
      expect(releaseEnvAllowed('dev'), isFalse,
          reason: 'Release + APP_ENV=dev → 构建配置检查失败');
      expect(releaseEnvAllowed('DEV'), isFalse,
          reason: '大小写归一化后仍应拒绝');
      expect(releaseEnvAllowed('prod'), isTrue,
          reason: 'Release + APP_ENV=prod → 构建配置检查通过');
      expect(releaseEnvAllowed(''), isTrue,
          reason: '未注入 define 时缺省 prod，正常放行');
      expect(releaseEnvAllowed('de'), isTrue,
          reason: '拼错的值按 prod 处理，不误拦');
    });
  });
}
