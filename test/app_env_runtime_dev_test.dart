import 'package:flutter_test/flutter_test.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';

/// 构建期 define 的运行期证据。
///
/// 平时（无 define）跳过；用 dev APK 的同一组 define 运行即可看到通过：
/// `flutter test test/app_env_runtime_dev_test.dart \
///    --dart-define=APP_ENV=dev --dart-define=CS_TEST_UNLOCK=true`
void main() {
  test('dev 运行期：解锁生效，更新源只有独立 dev 清单', () {
    expect(AppEnvConfig.isDev, isTrue);
    expect(AppEnvConfig.testUnlockEnabled, isTrue);
    final urls = AppEnvConfig.updateManifestUrls;
    expect(urls, hasLength(1));
    expect(urls.single, contains('/chunkspoke-releases/main/dev/'));
    expect(urls.single, isNot(contains('github.io/chunkspoke/')));
    expect(urls.single, isNot(contains('chunkspoke@main')));
    expect(urls.single, isNot(contains('chunkspoke/main/version.json')));
  }, skip: AppEnvConfig.isDev ? false : '需 --dart-define=APP_ENV=dev');

  test('prod 运行期：即使注入 CS_TEST_UNLOCK=true 也无效', () {
    expect(AppEnvConfig.isProd, isTrue);
    expect(AppEnvConfig.testUnlockEnabled, isFalse);
    expect(AppEnvConfig.updateManifestUrls, hasLength(3));
    expect(AppEnvConfig.audioPackManifestUrl, isNull);
  }, skip: AppEnvConfig.isDev ? '需 --dart-define=APP_ENV=prod' : false);
}
