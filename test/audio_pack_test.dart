import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/audio_pack.dart';

void main() {
  final bytes = utf8.encode('abc');
  final sha = AudioPackVerifier.sha256Hex(bytes);

  Map<String, dynamic> manifest({String? shaOverride, int? sizeOverride}) => {
        'schemaVersion': 1,
        'channel': 'dev',
        'packVersion': 'dev-1',
        'files': [
          {
            'path': 'a.wav',
            'sha256': shaOverride ?? sha,
            'size': sizeOverride ?? bytes.length,
            'text': 'Hello',
          }
        ],
      };

  group('manifest schema', () {
    test('合法清单可解析并建立文本索引', () {
      final m = AudioPackManifest.parse(manifest());
      expect(m.channel, 'dev');
      expect(m.files, hasLength(1));
      expect(m.byText['Hello']?.path, 'a.wav');
    });

    test('拒绝非 64 位 sha256', () {
      expect(() => AudioPackManifest.parse(manifest(shaOverride: 'abc')),
          throwsFormatException);
    });

    test('拒绝非正 size', () {
      expect(() => AudioPackManifest.parse(manifest(sizeOverride: 0)),
          throwsFormatException);
    });

    test('拒绝路径穿越', () {
      final m = manifest();
      (m['files'] as List).first['path'] = '../evil.wav';
      expect(() => AudioPackManifest.parse(m), throwsFormatException);
    });

    test('拒绝空 files', () {
      final m = manifest();
      m['files'] = <dynamic>[];
      expect(() => AudioPackManifest.parse(m), throwsFormatException);
    });
  });

  group('完整性校验', () {
    test('字节数与 sha256 都匹配 → 通过', () {
      final f = AudioPackFile(path: 'a.wav', sha256: sha, size: bytes.length);
      expect(AudioPackVerifier.verifyBytes(bytes, f), isTrue);
    });
    test('字节被篡改 → 拒绝', () {
      final f = AudioPackFile(path: 'a.wav', sha256: sha, size: bytes.length);
      expect(AudioPackVerifier.verifyBytes(utf8.encode('abd'), f), isFalse);
    });
    test('大小不符 → 拒绝（不只看 hash）', () {
      final f = AudioPackFile(path: 'a.wav', sha256: sha, size: bytes.length + 1);
      expect(AudioPackVerifier.verifyBytes(bytes, f), isFalse);
    });
  });

  group('安装器 + 回退', () {
    late Directory tmp;
    late Directory pack;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('cs_audio_pack_test');
      pack = Directory(p.join(tmp.path, 'pack'));
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    // 测试经 @visibleForTesting 的 forEnv 显式声明 dev 环境；
    // 生产路径只能用默认构造，环境判据恒取 AppEnvConfig.env。
    AudioPackInstaller installer(http.Client c) => AudioPackInstaller.forEnv(
          client: c,
          packDir: () async => pack,
          manifestUrl: 'https://x.test/dev/audio/manifest.json',
          enabled: true,
          env: AppEnv.dev,
        );

    test('下载 + 校验通过 → 安装；坏文件 → 丢弃且旧包不动', () async {
      var tamper = false;
      final client = MockClient((req) async {
        if (req.url.path.endsWith('manifest.json')) {
          return http.Response(jsonEncode(manifest()), 200);
        }
        if (req.url.path.endsWith('a.wav')) {
          return http.Response.bytes(
              tamper ? utf8.encode('bad') : bytes, 200);
        }
        return http.Response('', 404);
      });

      expect(await installer(client).install(), isTrue);
      final installed = File(p.join(pack.path, 'manifest.json'));
      expect(await installed.exists(), isTrue);
      final before = await installed.readAsString();
      expect(await File(p.join(pack.path, 'files', 'a.wav')).readAsBytes(),
          bytes);

      tamper = true;
      expect(await installer(client).install(), isFalse,
          reason: 'sha256/大小不符必须失败');
      expect(await installed.readAsString(), before,
          reason: '失败不得覆盖已安装旧包');
      expect(await File(p.join(pack.path, 'files', 'a.wav')).readAsBytes(),
          bytes);
    });

    test('manifest 404 → 失败且不创建包目录', () async {
      final client = MockClient((_) async => http.Response('', 404));
      expect(await installer(client).install(), isFalse);
      expect(await pack.exists(), isFalse);
    });
  });

  group('PackagedListeningVoice 骨架', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('cs_pack_voice_test');
    });
    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('无包 → preferHd=false 且合成回退 false', () async {
      final v = PackagedListeningVoice.forEnv(
          packDir: () async => Directory(p.join(tmp.path, 'missing')),
          enabled: true,
          env: AppEnv.dev);
      expect(v.preferHd, isFalse);
      expect(
          await v.synthesizeToFile('Hello', p.join(tmp.path, 'out.wav'),
              hd: true, rate: 1.0),
          isFalse);
      expect(await File(p.join(tmp.path, 'out.wav')).exists(), isFalse);
    });

    test('有包且文本命中 → 复制并校验', () async {
      final pack = Directory(p.join(tmp.path, 'pack'));
      await Directory(p.join(pack.path, 'files')).create(recursive: true);
      await File(p.join(pack.path, 'manifest.json'))
          .writeAsString(jsonEncode(manifest()));
      await File(p.join(pack.path, 'files', 'a.wav')).writeAsBytes(bytes);
      final out = p.join(tmp.path, 'out.wav');
      final v = PackagedListeningVoice.forEnv(
          packDir: () async => pack, enabled: true, env: AppEnv.dev);
      expect(v.preferHd, isFalse, reason: '懒加载，首次合成前不宣称可用');
      expect(await v.synthesizeToFile('Hello', out, hd: true, rate: 1.0),
          isTrue);
      expect(await File(out).readAsBytes(), bytes);
      expect(v.preferHd, isTrue);
    });

    test('变速（非 1.0）不接包，交回现有管线', () async {
      final v = PackagedListeningVoice.forEnv(
          packDir: () async => tmp, enabled: true, env: AppEnv.dev);
      expect(
          await v.synthesizeToFile('Hello', p.join(tmp.path, 'out.wav'),
              hd: true, rate: 1.25),
          isFalse);
    });
  });

  group('R-1 dev/prod 环境硬闸（负向测试）', () {
    const devManifest = 'https://x.test/dev/audio/manifest.json';
    late Directory tmp;
    late Directory pack;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('cs_audio_gate_test');
      pack = Directory(p.join(tmp.path, 'pack'));
    });
    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    http.Client okClient({required List<Uri> seen}) => MockClient((req) async {
          seen.add(req.url);
          if (req.url.path.endsWith('manifest.json')) {
            return http.Response(jsonEncode(manifest()), 200);
          }
          if (req.url.path.endsWith('a.wav')) {
            return http.Response.bytes(bytes, 200);
          }
          return http.Response('', 404);
        });

    AudioPackInstaller forEnv(AppEnv env, bool enabled, http.Client c,
            {String url = devManifest}) =>
        AudioPackInstaller.forEnv(
          client: c,
          packDir: () async => pack,
          manifestUrl: url,
          enabled: enabled,
          env: env,
        );

    test('判据纯函数：prod + requested=true 恒 false', () {
      expect(resolveAudioPackEnabled(env: AppEnv.dev, requested: true), isTrue);
      expect(resolveAudioPackEnabled(env: AppEnv.dev, requested: false), isFalse);
      expect(resolveAudioPackEnabled(env: AppEnv.prod, requested: false), isFalse);
      // R-1 核心：显式 true 也不能覆盖 prod 环境判据。
      expect(resolveAudioPackEnabled(env: AppEnv.prod, requested: true), isFalse);
    });

    test('① dev + enabled=true：允许', () async {
      final seen = <Uri>[];
      expect(await forEnv(AppEnv.dev, true, okClient(seen: seen)).install(),
          isTrue);
      expect(seen, isNotEmpty, reason: 'dev 确实发起了下载');
      expect(await File(p.join(pack.path, 'manifest.json')).exists(), isTrue);
    });

    test('② dev + enabled=false：禁止（不发请求、不建目录）', () async {
      final seen = <Uri>[];
      expect(await forEnv(AppEnv.dev, false, okClient(seen: seen)).install(),
          isFalse);
      expect(seen, isEmpty);
      expect(await pack.exists(), isFalse);
    });

    test('③ prod + enabled=false：禁止', () async {
      final seen = <Uri>[];
      expect(await forEnv(AppEnv.prod, false, okClient(seen: seen)).install(),
          isFalse);
      expect(seen, isEmpty);
    });

    test('④ prod + enabled=true：仍然禁止（R-1 关键证据）', () async {
      final seen = <Uri>[];
      expect(await forEnv(AppEnv.prod, true, okClient(seen: seen)).install(),
          isFalse,
          reason: '显式 enabled:true 不得越过 prod 环境判据');
      expect(seen, isEmpty, reason: 'prod 不应发起任何网络请求');
      expect(await pack.exists(), isFalse, reason: 'prod 不应创建包目录');
      expect(await Directory('${pack.path}.staging').exists(), isFalse);
    });

    test('⑤ prod + dev manifest：禁止', () async {
      final seen = <Uri>[];
      // 构造时直接给 dev 清单地址，prod 环境仍须拒绝。
      expect(
          await forEnv(AppEnv.prod, true, okClient(seen: seen), url: devManifest)
              .install(),
          isFalse);
      expect(seen, isEmpty);
      expect(await pack.exists(), isFalse);
    });

    test('⑥ prod + dev URL（调用时注入）：禁止', () async {
      final seen = <Uri>[];
      expect(
          await forEnv(AppEnv.prod, true, okClient(seen: seen))
              .install(manifestUrl: devManifest),
          isFalse,
          reason: 'install 的 URL 参数也不能覆盖 prod 硬闸');
      expect(seen, isEmpty);
      expect(await pack.exists(), isFalse);
    });

    test('默认构造（生产路径）：prod 下 enabled:true 也不装', () async {
      // 本套件不带 APP_ENV define，AppEnvConfig.env 为 prod；
      // 默认构造不接受 env 参数，正是生产调用路径。
      expect(AppEnvConfig.env, AppEnv.prod,
          reason: '该用例需在无 APP_ENV define 的 prod 默认环境下运行');
      final seen = <Uri>[];
      expect(
          await AudioPackInstaller(
            client: okClient(seen: seen),
            packDir: () async => pack,
            manifestUrl: devManifest,
            enabled: true,
          ).install(),
          isFalse);
      expect(seen, isEmpty);
    });

    test('PackagedListeningVoice：prod + enabled=true 仍不读包', () async {
      await Directory(p.join(pack.path, 'files')).create(recursive: true);
      await File(p.join(pack.path, 'manifest.json'))
          .writeAsString(jsonEncode(manifest()));
      await File(p.join(pack.path, 'files', 'a.wav')).writeAsBytes(bytes);
      final v = PackagedListeningVoice.forEnv(
          packDir: () async => pack, enabled: true, env: AppEnv.prod);
      final out = p.join(tmp.path, 'out.wav');
      expect(await v.synthesizeToFile('Hello', out, hd: true, rate: 1.0),
          isFalse);
      expect(v.preferHd, isFalse);
      expect(await File(out).exists(), isFalse);
    });
  });

  group('HTTPS、重复安装与清单校验', () {
    late Directory tmp;
    late Directory pack;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('cs_audio_extra_test');
      pack = Directory(p.join(tmp.path, 'pack'));
    });
    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    AudioPackInstaller devInstaller(http.Client c, {String? url}) =>
        AudioPackInstaller.forEnv(
          client: c,
          packDir: () async => pack,
          manifestUrl: url ?? 'https://x.test/dev/audio/manifest.json',
          enabled: true,
          env: AppEnv.dev,
        );

    http.Client okClient() => MockClient((req) async {
          if (req.url.path.endsWith('manifest.json')) {
            return http.Response(jsonEncode(manifest()), 200);
          }
          return http.Response.bytes(bytes, 200);
        });

    test('http:// 明文地址被拒绝', () async {
      expect(
          await devInstaller(okClient(), url: 'http://x.test/dev/manifest.json')
              .install(),
          isFalse);
      expect(await pack.exists(), isFalse);
    });

    test('重复安装：内容一致、不残留 staging/old', () async {
      expect(await devInstaller(okClient()).install(), isTrue);
      expect(await devInstaller(okClient()).install(), isTrue);
      expect(await File(p.join(pack.path, 'files', 'a.wav')).readAsBytes(),
          bytes);
      expect(await Directory('${pack.path}.staging').exists(), isFalse);
      expect(await Directory('${pack.path}.old').exists(), isFalse);
    });

    test('非 dev channel 的清单被拒绝，不创建包目录', () async {
      final client = MockClient((req) async {
        if (req.url.path.endsWith('manifest.json')) {
          final m = manifest();
          m['channel'] = 'prod';
          return http.Response(jsonEncode(m), 200);
        }
        return http.Response.bytes(bytes, 200);
      });
      expect(await devInstaller(client).install(), isFalse);
      expect(await pack.exists(), isFalse);
    });

    test('错误 schemaVersion 被拒绝', () async {
      final client = MockClient((req) async {
        if (req.url.path.endsWith('manifest.json')) {
          final m = manifest();
          m['schemaVersion'] = 2;
          return http.Response(jsonEncode(m), 200);
        }
        return http.Response.bytes(bytes, 200);
      });
      expect(await devInstaller(client).install(), isFalse);
    });

    test('重复 path 被拒绝', () {
      final m = manifest();
      final first = (m['files'] as List).first;
      m['files'] = <dynamic>[first, first];
      expect(() => AudioPackManifest.parse(m), throwsFormatException);
    });
  });

  group('缓存目录与清单地址隔离', () {
    test('prod/dev 缓存目录名固定且互斥', () {
      expect(AppEnvConfig.prodListeningCacheDir, 'listening_audio');
      expect(AppEnvConfig.devListeningCacheDir, 'listening_audio_dev');
      expect(AppEnvConfig.prodListeningCacheDir,
          isNot(AppEnvConfig.devListeningCacheDir));
      expect(AppEnvConfig.listeningCacheDirName,
          AppEnvConfig.isDev
              ? AppEnvConfig.devListeningCacheDir
              : AppEnvConfig.prodListeningCacheDir);
    });

    test('prod 音频清单地址恒 null，不静默转向 dev', () {
      expect(resolveAudioPackManifestUrl(env: AppEnv.prod, audioBase: ''),
          isNull);
      expect(
          resolveAudioPackManifestUrl(
              env: AppEnv.prod, audioBase: 'https://x.test/dev'),
          isNull);
      expect(AppEnvConfig.audioPackManifestUrl,
          AppEnvConfig.isDev ? isNotNull : isNull);
    });

    test('dev 音频清单指向独立 dev 目录', () {
      expect(
          resolveAudioPackManifestUrl(
              env: AppEnv.dev, audioBase: 'https://x.test/dev'),
          'https://x.test/dev/audio/manifest.json');
    });
  });
}
