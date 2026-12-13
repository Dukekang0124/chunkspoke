import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/update/update_service.dart';

void main() {
  const prodUrls = <String>[
    'https://dukekang0124.github.io/chunkspoke/version.json',
    'https://cdn.jsdelivr.net/gh/Dukekang0124/chunkspoke@main/version.json',
    'https://raw.githubusercontent.com/Dukekang0124/chunkspoke/main/version.json',
  ];

  group('APP_ENV 解析', () {
    test('dev / DEV / 空格 → dev', () {
      expect(parseAppEnv('dev'), AppEnv.dev);
      expect(parseAppEnv(' DEV '), AppEnv.dev);
    });
    test('prod / 空 / 拼错 → prod', () {
      expect(parseAppEnv('prod'), AppEnv.prod);
      expect(parseAppEnv(''), AppEnv.prod);
      expect(parseAppEnv('development'), AppEnv.prod);
    });
  });

  group('CS_TEST_UNLOCK 只在 dev 生效', () {
    test('prod + 请求 true → false（编译期注入无效）', () {
      expect(resolveTestUnlock(isDev: false, requested: true), isFalse);
    });
    test('dev + 请求 true → true', () {
      expect(resolveTestUnlock(isDev: true, requested: true), isTrue);
    });
    test('dev 未请求 → false', () {
      expect(resolveTestUnlock(isDev: true, requested: false), isFalse);
    });
  });

  group('更新源隔离', () {
    test('dev 只访问独立 dev 清单，不含任何正式 URL', () {
      final urls = resolveUpdateManifestUrls(
        env: AppEnv.dev,
        devBase: 'https://example.test/chunkspoke-dev',
        prodUrls: prodUrls,
      );
      expect(urls, hasLength(1));
      expect(urls.single, startsWith('https://example.test/chunkspoke-dev'));
      for (final p in prodUrls) {
        expect(urls, isNot(contains(p)));
      }
      expect(urls.single, isNot(contains('dukekang0124.github.io/chunkspoke/')));
      expect(urls.single, isNot(contains('chunkspoke@main')));
      expect(urls.single, isNot(contains('chunkspoke/main/version.json')));
    });

    test('dev 默认 base 也指向独立 dev 目录', () {
      final urls = resolveUpdateManifestUrls(
        env: AppEnv.dev,
        devBase: '',
        prodUrls: prodUrls,
      );
      expect(urls.single, contains('/chunkspoke-releases/main/dev/'));
      expect(urls.single, isNot(contains('github.io/chunkspoke/')));
    });

    test('prod 保持原有三个源（顺序不变）', () {
      final urls = resolveUpdateManifestUrls(
        env: AppEnv.prod,
        devBase: 'https://example.test/chunkspoke-dev',
        prodUrls: prodUrls,
      );
      expect(urls, prodUrls);
      expect(UpdateService.manifestUrls, prodUrls);
    });
  });

  group('音频源 / 缓存目录隔离', () {
    test('prod 不提供音频清单', () {
      expect(
          resolveAudioPackManifestUrl(
              env: AppEnv.prod, audioBase: 'https://example.test/dev'),
          isNull);
    });
    test('dev 音频清单位于独立 audio/ 目录', () {
      final url = resolveAudioPackManifestUrl(
          env: AppEnv.dev, audioBase: 'https://example.test/dev');
      expect(url, 'https://example.test/dev/audio/manifest.json');
    });
    test('正式与 dev 缓存目录名不同', () {
      expect(AppEnvConfig.prodListeningCacheDir, 'listening_audio');
      expect(AppEnvConfig.devListeningCacheDir, 'listening_audio_dev');
      expect(AppEnvConfig.prodListeningCacheDir,
          isNot(AppEnvConfig.devListeningCacheDir));
    });
  });
}
