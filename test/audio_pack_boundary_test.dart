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

/// 与 android/app/build.gradle.kts 中 prod release 环境硬闸等价的判定结果。
class ReleaseEnvDecision {
  final bool allowed;
  final String reason;
  const ReleaseEnvDecision(this.allowed, this.reason);

  @override
  String toString() => allowed ? '放行' : '拒绝：$reason';
}

/// P-1 fail-closed 判据，与 Gradle 的 `appEnvValues` 一一对应：
/// 收集全部 `APP_ENV=` 值；>1 个一律拒绝（不看顺序、不取 firstOrNull/lastOrNull）；
/// 唯一值按 parseAppEnv 等价规则（trim + lowercase == dev）判定；
/// 缺省 / 空值 / 未知值一律放行，与 AppEnvConfig 的实际行为一致。
ReleaseEnvDecision resolveReleaseEnv(Iterable<String> defines) {
  final values = defines
      .map((d) => d.trim())
      .where((d) => d.startsWith('APP_ENV='))
      .map((d) => d.substring(d.indexOf('=') + 1).trim().toLowerCase())
      .toList();
  if (values.length > 1) {
    return ReleaseEnvDecision(false, '重复的 APP_ENV 定义（${values.length} 个）');
  }
  if (values.length == 1 && values.single == 'dev') {
    return const ReleaseEnvDecision(false, 'APP_ENV=dev');
  }
  return const ReleaseEnvDecision(true, '放行');
}

/// Dart `String.fromEnvironment` 的实际最终环境：重复 define 取最后一个，缺省 prod。
/// 只用于对照证明「放行的组合必然是 prod」，不是 Gradle 判定逻辑本身。
String dartFinalEnv(Iterable<String> defines) {
  var raw = 'prod';
  for (final d in defines.map((e) => e.trim())) {
    if (d.startsWith('APP_ENV=')) raw = d.substring(d.indexOf('=') + 1);
  }
  return raw.trim().toLowerCase() == 'dev' ? 'dev' : 'prod';
}

/// 单值判据，保留给既有断言使用；现在委托给 fail-closed 判据，避免两套逻辑漂移。
bool releaseEnvAllowed(String rawEnv) =>
    resolveReleaseEnv(['APP_ENV=$rawEnv']).allowed;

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

  group('R-1 + P-1 Release 构建配置约束', () {
    test('Gradle 硬闸为 fail-closed，且 CS_TEST_UNLOCK 闸原样保留', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('APP_ENV=dev'));
      expect(gradle, contains('appEnvValues.size > 1'),
          reason: '重复定义必须有独立的 fail-closed 分支');
      expect(gradle, contains('appEnvValues.singleOrNull() == "dev"'));
      expect(gradle, contains('禁止重复的 APP_ENV 定义'));
      expect(gradle, contains('startsWith("APP_ENV=")'));
      expect(gradle, contains('substringAfter(\'=\')'));
      // 只看真实代码行：注释里对比首值/尾值语义是说明，不是实现。
      final gradleCode = gradle
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      expect(gradleCode, isNot(contains('firstOrNull')),
          reason: 'P-1 不得继续依赖首值语义');
      expect(gradleCode, isNot(contains('lastOrNull')),
          reason: 'P-1 不得继续依赖尾值语义');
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
          reason: '空值按 prod 处理，正常放行');
      expect(releaseEnvAllowed('de'), isTrue,
          reason: '拼错的值按 prod 处理，不误拦');
    });
  });

  group('P-1 重复 APP_ENV fail-closed 矩阵', () {
    const prod = 'APP_ENV=prod';
    const dev = 'APP_ENV=dev';

    // 与 Gradle 真实入口矩阵一一对应；预期值来自「正式 Release 只允许唯一非 dev 值」。
    final cases = <String, ({List<String> defines, bool allowed})>{
      'prod': (defines: [prod], allowed: true),
      'dev': (defines: [dev], allowed: false),
      'prod,dev': (defines: [prod, dev], allowed: false),
      'dev,prod': (defines: [dev, prod], allowed: false),
      'prod,prod': (defines: [prod, prod], allowed: false),
      'dev,dev': (defines: [dev, dev], allowed: false),
      'APP_ENV 空值': (defines: ['APP_ENV='], allowed: true),
      'APP_ENV 缺省': (defines: <String>[], allowed: true),
      '未知值 unknown': (defines: ['APP_ENV=unknown'], allowed: true),
      '大小写差异 DEV': (defines: ['APP_ENV=DEV'], allowed: false),
      '大小写差异 Prod': (defines: ['APP_ENV=Prod'], allowed: true),
      '拼错值 de': (defines: ['APP_ENV=de'], allowed: true),
    };

    for (final entry in cases.entries) {
      final name = entry.key;
      final defines = entry.value.defines;
      final allowed = entry.value.allowed;
      test('$name → ${allowed ? '放行' : '拒绝'}', () {
        final decision = resolveReleaseEnv(defines);
        expect(decision.allowed, allowed, reason: '$name: $decision');
        // 放行的组合，Dart 最终环境必须是 prod：Gradle 与 Dart 判断一致。
        if (allowed) {
          expect(dartFinalEnv(defines), 'prod',
              reason: '放行的组合不得在 Dart 侧变成 dev');
        }
      });
    }

    test('重复定义无论排列顺序一律拒绝（不依赖首值/尾值）', () {
      for (final defines in <List<String>>[
        [prod, dev],
        [dev, prod],
        [prod, prod],
        [dev, dev],
        [prod, 'APP_ENV=unknown', dev],
        ['APP_ENV=', dev],
      ]) {
        expect(resolveReleaseEnv(defines).allowed, isFalse,
            reason: '重复定义 ${defines.join(', ')} 必须被拒绝');
      }
      // 唯一值仍需按内容判定，不能因为「有重复就一律拒」误伤正常 prod。
      expect(resolveReleaseEnv([prod]).allowed, isTrue);
      expect(resolveReleaseEnv([]).allowed, isTrue);
    });

    test('重复定义组合若放行，Dart 与 Gradle 必然不一致（反证）', () {
      // 证明 P-1 的危害确实存在：放开重复定义时，prod,dev 在 Dart 侧是 dev。
      expect(dartFinalEnv([prod, dev]), 'dev');
      expect(resolveReleaseEnv([prod, dev]).allowed, isFalse,
          reason: '所以 fail-closed 必须拒绝，而不是选首值或尾值');
      expect(dartFinalEnv([dev, prod]), 'prod');
      expect(resolveReleaseEnv([dev, prod]).allowed, isFalse,
          reason: '即使 Dart 侧恰好是 prod，重复定义也必须拒绝');
    });
  });
}
