// OTA 音频包：schema + 完整性校验 + 安装器 + 播放音色骨架。
//
// 范围（2026-12-08 内部测试包）：
// - manifest 记录每个文件的 sha256 与字节数，下载后必须逐一校验；
// - 校验失败丢弃 staging 目录，绝不覆盖已安装的包，调用方回退现有 TTS 管线；
// - 只有 dev 构建会读取/安装；prod 永远返回 null / false；
// - 生产安全边界由 [AppEnvConfig.env] 单一判据决定，构造参数无法覆盖（R-1）。
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_env.dart';
import 'listening_audio.dart';

const int kAudioPackSchemaVersion = 1;
const String kAudioPackChannelDev = 'dev';

final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// 音频包启用的唯一判据：**prod 恒 false**。
///
/// [requested] 只表示「调用方是否请求启用」，不能单独决定安全边界；
/// 必须与 [env]（生产路径恒取 [AppEnvConfig.env]）同时成立。
/// 抽成纯函数是为了单测能直接证明「prod + requested=true 仍然无效」，
/// 而不是靠阅读构造参数推断安全。
bool resolveAudioPackEnabled({required AppEnv env, required bool requested}) =>
    env == AppEnv.dev && requested;

/// manifest 中的单个音频文件。`text` 用于句级 WAV 的文本索引（可选）。
class AudioPackFile {
  const AudioPackFile({
    required this.path,
    required this.sha256,
    required this.size,
    this.text = '',
  });

  final String path;
  final String sha256;
  final int size;
  final String text;

  static AudioPackFile parse(Object? raw) {
    if (raw is! Map) throw const FormatException('音频文件项必须是对象');
    final path = (raw['path'] ?? '').toString().trim();
    final sha = (raw['sha256'] ?? '').toString().trim().toLowerCase();
    final size = raw['size'];
    if (path.isEmpty) throw const FormatException('音频文件缺少 path');
    if (path.startsWith('/') ||
        path.startsWith('\\') ||
        p.isAbsolute(path) ||
        p.split(path).contains('..')) {
      throw FormatException('音频文件 path 非法：$path');
    }
    if (!_sha256Hex.hasMatch(sha)) {
      throw FormatException('音频文件 sha256 非法：$path');
    }
    if (size is! int || size <= 0) {
      throw FormatException('音频文件 size 非法：$path');
    }
    return AudioPackFile(
      path: p.normalize(path),
      sha256: sha,
      size: size,
      text: (raw['text'] ?? '').toString(),
    );
  }
}

class AudioPackManifest {
  const AudioPackManifest({
    required this.schemaVersion,
    required this.channel,
    required this.packVersion,
    required this.files,
  });

  final int schemaVersion;
  final String channel;
  final String packVersion;
  final List<AudioPackFile> files;

  static AudioPackManifest parse(Map<String, dynamic> json) {
    final schema = json['schemaVersion'];
    if (schema != kAudioPackSchemaVersion) {
      throw FormatException('不支持的音频包 schemaVersion: $schema');
    }
    final channel = (json['channel'] ?? '').toString().trim();
    if (channel.isEmpty) throw const FormatException('音频包缺少 channel');
    final packVersion = (json['packVersion'] ?? '').toString().trim();
    if (packVersion.isEmpty) throw const FormatException('音频包缺少 packVersion');
    final rawFiles = json['files'];
    if (rawFiles is! List || rawFiles.isEmpty) {
      throw const FormatException('音频包 files 不能为空');
    }
    final files = rawFiles.map(AudioPackFile.parse).toList(growable: false);
    final seen = <String>{};
    for (final f in files) {
      if (!seen.add(f.path)) {
        throw FormatException('音频包文件重复：${f.path}');
      }
    }
    return AudioPackManifest(
      schemaVersion: schema as int,
      channel: channel,
      packVersion: packVersion,
      files: files,
    );
  }

  /// 句级文本索引；同文本重复出现时取第一条（安装器已校验唯一 path）。
  Map<String, AudioPackFile> get byText {
    final out = <String, AudioPackFile>{};
    for (final f in files) {
      final key = f.text.trim();
      if (key.isNotEmpty) out.putIfAbsent(key, () => f);
    }
    return out;
  }
}

class AudioPackVerifier {
  const AudioPackVerifier._();

  static String sha256Hex(List<int> bytes) =>
      crypto.sha256.convert(bytes).toString();

  static bool verifyBytes(List<int> bytes, AudioPackFile file) {
    if (bytes.length != file.size) return false;
    return sha256Hex(bytes) == file.sha256;
  }

  static Future<bool> verifyFile(File f, AudioPackFile expected) async {
    if (!await f.exists()) return false;
    final length = await f.length();
    if (length != expected.size) return false;
    final digest = await crypto.sha256.bind(f.openRead()).first;
    return digest.toString() == expected.sha256;
  }
}

/// 下载 → 校验 → 原子替换。任何一步失败都返回 false，并清掉 staging，
/// 已存在的旧包保持原样；调用方据此回退现有 TTS 管线。
class AudioPackInstaller {
  /// 生产构造：环境判据恒取 [AppEnvConfig.env]，**不暴露 env 注入入口**。
  /// [enabled] 只是「请求启用」，prod 下即使传 true 也不会生效。
  AudioPackInstaller({
    http.Client? client,
    Future<Directory> Function()? packDir,
    String? manifestUrl,
    bool? enabled,
    Duration timeout = const Duration(seconds: 15),
  }) : this._(
          client: client,
          packDir: packDir,
          manifestUrl: manifestUrl,
          requested: enabled ?? true,
          env: AppEnvConfig.env,
          viaTestSeam: false,
          timeout: timeout,
        );

  /// 仅测试：显式指定环境判据以覆盖 dev/prod 矩阵。
  /// `@visibleForTesting` 只是静态提示，不是安全边界；真正的边界是
  /// 私有构造体中的 [kReleaseMode] 硬拒（Release 构建调用即抛错）+
  /// Gradle 拒绝 prod release 注入 `APP_ENV=dev` + CI 静态断言测试。
  @visibleForTesting
  AudioPackInstaller.forEnv({
    http.Client? client,
    Future<Directory> Function()? packDir,
    String? manifestUrl,
    bool? enabled,
    required AppEnv env,
    Duration timeout = const Duration(seconds: 15),
  }) : this._(
          client: client,
          packDir: packDir,
          manifestUrl: manifestUrl,
          requested: enabled ?? true,
          env: env,
          viaTestSeam: true,
          timeout: timeout,
        );

  AudioPackInstaller._({
    http.Client? client,
    Future<Directory> Function()? packDir,
    String? manifestUrl,
    required bool requested,
    required AppEnv env,
    required bool viaTestSeam,
    required this.timeout,
  })  : _client = client,
        _packDir = packDir ?? _defaultPackDir,
        _manifestUrl = manifestUrl,
        _env = env,
        _enabled = resolveAudioPackEnabled(env: env, requested: requested) {
    // R-1 运行时边界：测试注入构造在 Release 产物中不可达。
    // kReleaseMode 是编译期常量，AOT 不会把这段优化掉；
    // flutter test（kReleaseMode=false）不受影响，dev/prod 矩阵仍可跑。
    if (viaTestSeam && kReleaseMode) {
      throw StateError('AudioPackInstaller.forEnv 仅允许测试/调试构建使用');
    }
  }

  final http.Client? _client;
  final Future<Directory> Function() _packDir;
  final String? _manifestUrl;

  /// 构造时锁定的环境判据；调用方无法在 install 时改写。
  final AppEnv _env;
  final bool _enabled;
  final Duration timeout;

  static Future<Directory> _defaultPackDir() async {
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, AppEnvConfig.devAudioPackDirName));
  }

  Future<bool> install({String? manifestUrl}) async {
    // 硬闸：环境判据在构造时锁定，enabled / manifestUrl 都无法覆盖 prod 限制。
    // 不满足时直接返回，不发任何网络请求、不创建 staging 目录。
    if (_env != AppEnv.dev || !_enabled) return false;
    final url = (manifestUrl ?? _manifestUrl ?? AppEnvConfig.audioPackManifestUrl)
        ?.trim();
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return false;

    final created = _client == null;
    final client = _client ?? http.Client();
    final dest = await _packDir();
    final staging = Directory('${dest.path}.staging');
    try {
      if (await staging.exists()) await staging.delete(recursive: true);
      await staging.create(recursive: true);

      final mr = await client.get(Uri.parse(url)).timeout(timeout);
      if (mr.statusCode != 200) return false;
      final decoded = jsonDecode(mr.body);
      if (decoded is! Map<String, dynamic>) return false;
      final manifest = AudioPackManifest.parse(decoded);
      if (manifest.channel != kAudioPackChannelDev) return false;

      final base = url.substring(0, url.lastIndexOf('/') + 1);
      for (final f in manifest.files) {
        final r = await client.get(Uri.parse('$base${f.path}')).timeout(timeout);
        if (r.statusCode != 200 ||
            !AudioPackVerifier.verifyBytes(r.bodyBytes, f)) {
          return false;
        }
        final out = File(p.join(staging.path, 'files', f.path));
        await out.parent.create(recursive: true);
        await out.writeAsBytes(r.bodyBytes, flush: true);
      }
      await File(p.join(staging.path, 'manifest.json'))
          .writeAsString(jsonEncode(decoded), flush: true);

      // 全部通过后才替换旧包；替换失败时旧包仍在。
      if (await dest.exists()) {
        final backup = Directory('${dest.path}.old');
        if (await backup.exists()) await backup.delete(recursive: true);
        await dest.rename(backup.path);
        try {
          await staging.rename(dest.path);
          await backup.delete(recursive: true);
        } catch (_) {
          if (await dest.exists()) await dest.delete(recursive: true);
          if (await backup.exists()) await backup.rename(dest.path);
          rethrow;
        }
      } else {
        await dest.parent.create(recursive: true);
        await staging.rename(dest.path);
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      if (await staging.exists()) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
      if (created) client.close();
    }
  }
}

/// 预生成音频包的合成骨架。
///
/// 现在没有真实包时 `preferHd=false` 且 `synthesizeToFile` 返回 false，
/// 主管线会逐句回落到系统 TTS，行为与接入前一致。
class PackagedListeningVoice implements ListeningVoice {
  /// 生产构造：环境判据恒取 [AppEnvConfig.env]，不暴露 env 注入入口。
  PackagedListeningVoice({
    Future<Directory> Function()? packDir,
    bool? enabled,
  }) : this._(
          packDir: packDir,
          requested: enabled ?? true,
          env: AppEnvConfig.env,
          viaTestSeam: false,
        );

  /// 仅测试：显式指定环境判据以覆盖 dev/prod 矩阵。
  @visibleForTesting
  PackagedListeningVoice.forEnv({
    Future<Directory> Function()? packDir,
    bool? enabled,
    required AppEnv env,
  }) : this._(
          packDir: packDir,
          requested: enabled ?? true,
          env: env,
          viaTestSeam: true,
        );

  PackagedListeningVoice._({
    Future<Directory> Function()? packDir,
    required bool requested,
    required AppEnv env,
    required bool viaTestSeam,
  })  : _packDir = packDir ?? AudioPackInstaller._defaultPackDir,
        _env = env,
        _enabled = resolveAudioPackEnabled(env: env, requested: requested) {
    // 与安装器同源的 R-1 运行时边界。
    if (viaTestSeam && kReleaseMode) {
      throw StateError('PackagedListeningVoice.forEnv 仅允许测试/调试构建使用');
    }
  }

  final Future<Directory> Function() _packDir;
  final AppEnv _env;
  final bool _enabled;

  AudioPackManifest? _manifest;
  Map<String, AudioPackFile> _byText = const {};
  Directory? _dir;
  bool _loaded = false;

  Future<bool> _load() async {
    if (_loaded) return _manifest != null;
    _loaded = true;
    // 与安装器同源硬闸：prod 下即便构造时传 enabled:true 也不读包。
    if (_env != AppEnv.dev || !_enabled) return false;
    try {
      final dir = await _packDir();
      _dir = dir;
      final f = File(p.join(dir.path, 'manifest.json'));
      if (!await f.exists()) return false;
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map<String, dynamic>) return false;
      final m = AudioPackManifest.parse(decoded);
      if (m.channel != kAudioPackChannelDev) return false;
      _manifest = m;
      _byText = m.byText;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  bool get preferHd => _manifest != null;

  @override
  String get fileExtension => 'wav';

  @override
  String get voiceKey => 'packaged:${_manifest?.packVersion ?? 'none'}';

  @override
  String get systemVoiceKey => voiceKey;

  @override
  Future<bool> synthesizeToFile(
    String text,
    String fullPath, {
    required bool hd,
    required double rate,
  }) async {
    // 首版音频包只按原速生成；变速仍交回现有管线。
    if ((rate - 1.0).abs() > 0.001) return false;
    if (!await _load()) return false;
    final entry = _byText[text.trim()];
    final dir = _dir;
    if (entry == null || dir == null) return false;
    try {
      final src = File(p.join(dir.path, 'files', entry.path));
      if (!await AudioPackVerifier.verifyFile(src, entry)) return false;
      final out = File(fullPath);
      await out.parent.create(recursive: true);
      await src.copy(fullPath);
      return true;
    } catch (_) {
      return false;
    }
  }
}
