// 环境开关的唯一入口：更新源、音频源、缓存目录、测试解锁、调试开关都从这里取。
//
// 设计约束（内部测试包，2026-12-08）：
// 1. `APP_ENV=dev` 才允许任何测试行为；缺省/未知值一律按 prod 处理。
// 2. prod 永远使用原有三个更新源；dev 只访问独立 dev 清单，绝不回退正式源。
// 3. `CS_TEST_UNLOCK` 只在 dev 生效；prod 即使被注入 define 也无效
//    （Gradle 另有一道构建期拦截，见 android/app/build.gradle.kts）。
// 4. 正式包的数据/缓存路径保持原样；dev 路径带 `_dev` 标记，互不读取。
import 'package:flutter/foundation.dart';

/// 独立的 dev 目录（releases 仓库内的 dev/，与正式 version.json 无关）。
const String kDefaultDevBase =
    'https://raw.githubusercontent.com/Dukekang0124/chunkspoke-releases/main/dev';

enum AppEnv { dev, prod }

/// 宽松解析：只认小写/大写 `dev`，其余（含空、拼错）全部当 prod。
AppEnv parseAppEnv(String raw) {
  return raw.trim().toLowerCase() == 'dev' ? AppEnv.dev : AppEnv.prod;
}

/// 测试解锁的纯函数判据。抽出来是为了单测能直接证明「prod + 注入 = 无效」，
/// 不依赖构建期的 `String.fromEnvironment`。
bool resolveTestUnlock({required bool isDev, required bool requested}) {
  return isDev && requested;
}

/// V1/V3 开发测试音色能力的纯函数判据（独立于商业测试解锁）。
///
/// 与 [resolveTestUnlock] 分开，是为了让「开放双音色试听」不需要顺带解锁
/// 专业版/关卡；prod 恒 false，dev 也必须显式请求。
bool resolveDevVoiceTest({required bool isDev, required bool requested}) {
  return isDev && requested;
}

/// 更新清单地址的纯函数。dev 只返回 dev 清单一条；prod 返回原有三条。
List<String> resolveUpdateManifestUrls({
  required AppEnv env,
  required String devBase,
  required List<String> prodUrls,
}) {
  if (env != AppEnv.dev) return List<String>.unmodifiable(prodUrls);
  final base = devBase.trim().isEmpty ? kDefaultDevBase : devBase.trim();
  final normalized = base.endsWith('/')
      ? base.substring(0, base.length - 1)
      : base;
  final url =
      normalized.endsWith('.json') ? normalized : '$normalized/version.json';
  return List<String>.unmodifiable(<String>[url]);
}

/// 音频包清单地址：只有 dev 有值；prod 恒为 null（不读任何 dev 音频清单）。
String? resolveAudioPackManifestUrl({
  required AppEnv env,
  required String audioBase,
}) {
  if (env != AppEnv.dev) return null;
  final base = audioBase.trim().isEmpty ? kDefaultDevBase : audioBase.trim();
  final normalized = base.endsWith('/')
      ? base.substring(0, base.length - 1)
      : base;
  if (normalized.endsWith('.json')) return normalized;
  // 默认 base 指向 dev 根目录时，音频清单在其 audio/ 子目录。
  final audioDir =
      normalized.endsWith('/audio') ? normalized : '$normalized/audio';
  return '$audioDir/manifest.json';
}

class AppEnvConfig {
  AppEnvConfig._();

  // ---- 编译期开关 -----------------------------------------------------------

  static const String rawEnv = String.fromEnvironment(
    'APP_ENV',
    defaultValue: 'prod',
  );

  /// dev 更新/音频域名。留空则用默认的独立 dev 目录（不是正式包清单）。
  static const String otaBaseEnv = String.fromEnvironment(
    'CS_OTA_BASE',
    defaultValue: '',
  );

  static const String audioBaseEnv = String.fromEnvironment(
    'CS_AUDIO_BASE',
    defaultValue: '',
  );

  static const bool testUnlockRequested = bool.fromEnvironment(
    'CS_TEST_UNLOCK',
    defaultValue: false,
  );

  /// V1/V3 开发测试音色能力开关：只在 dev flavor + APP_ENV=dev + 显式请求时生效。
  /// prod 构建另有 Gradle 硬闸（见 android/app/build.gradle.kts）。
  static const bool devVoiceTestRequested = bool.fromEnvironment(
    'CS_DEV_VOICE',
    defaultValue: false,
  );

  // ---- 固定地址 -------------------------------------------------------------

  /// 正式包原有三个更新源（顺序与文案均不可变）。
  static const String prodPagesManifestUrl =
      'https://dukekang0124.github.io/chunkspoke/version.json';
  static const String prodJsDelivrManifestUrl =
      'https://cdn.jsdelivr.net/gh/Dukekang0124/chunkspoke@main/version.json';
  static const String prodRawManifestUrl = String.fromEnvironment(
    'CHUNKSPOKE_UPDATE_URL',
    defaultValue:
        'https://raw.githubusercontent.com/Dukekang0124/chunkspoke/main/version.json',
  );

  static const List<String> prodUpdateManifestUrls = <String>[
    prodPagesManifestUrl,
    prodJsDelivrManifestUrl,
    prodRawManifestUrl,
  ];

  // ---- 运行期派生 -----------------------------------------------------------

  static AppEnv get env => parseAppEnv(rawEnv);
  static bool get isDev => env == AppEnv.dev;
  static bool get isProd => !isDev;

  /// prod 永远 false；dev 也必须显式请求才 true。
  static bool get testUnlockEnabled =>
      resolveTestUnlock(isDev: isDev, requested: testUnlockRequested);

  /// V1/V3 开发测试音色能力：prod 恒 false；dev 需 `--dart-define=CS_DEV_VOICE=true`。
  /// 与 [testUnlockEnabled] 相互独立，互不连带放开。
  static bool get devVoiceTestEnabled =>
      resolveDevVoiceTest(isDev: isDev, requested: devVoiceTestRequested);

  static List<String> get updateManifestUrls => resolveUpdateManifestUrls(
        env: env,
        devBase: otaBaseEnv,
        prodUrls: prodUpdateManifestUrls,
      );

  /// prod 为 null；dev 为独立音频清单。
  static String? get audioPackManifestUrl => resolveAudioPackManifestUrl(
        env: env,
        audioBase: audioBaseEnv,
      );

  static const String prodListeningCacheDir = 'listening_audio';
  static const String devListeningCacheDir = 'listening_audio_dev';

  /// 正式包保持 `listening_audio`；dev 用 `listening_audio_dev`。
  static String get listeningCacheDirName =>
      isDev ? devListeningCacheDir : prodListeningCacheDir;

  /// dev 音频包落盘目录（support 目录下）。正式包不会读取。
  static const String devAudioPackDirName = 'audio_pack_dev';

  /// 运行期切换：仅 dev 的预览页可见。默认 false = 走原有 TTS 管线。
  static final ValueNotifier<bool> packagedAudioEnabled =
      ValueNotifier<bool>(false);
}
