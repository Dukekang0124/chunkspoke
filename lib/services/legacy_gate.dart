import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

/// 1.5.10（#209 通道版）· 老用户身份判据（D1）。
///
/// 判据只有一条：**首启时 `chunkspoke.db` 文件在不在**。结论落在**库外**的
/// `legacy.flag` 上，写过一次就永不重写（幂等）。
///
/// 为什么不能放 kv：`kv` 表在 `chunkspoke.db` 里，为了写标记而去开库，判据自己
/// 就把 DB 文件造出来了 → 全员判成老用户，1.6.0 的内容墙当场失效（方案 §8-4 反例）。
///
/// 不可逆点：清数据会连 `legacy.flag` 一起抹掉。1.5.10 的导出件仍带
/// [kLegacyFlagYes]，但 **1.10.1 起导入不再采纳它**（P0-1）。
///
/// 为什么收回 D1 的写回：身份原来只认「文件里的字符串」，于是任何一份老用户
/// 备份都能让一台新机器终身全量——备份功能永久免费，群里要一份就成立。
/// 现在身份只认本机首启判据；清过数据/换机的老用户走人工发码（免费 PRO 码），
/// 不再让文件替本机作证。要恢复「同机恢复」，必须先有能跨清数据存活的机器指纹，
/// 当前没有，所以宁可少恢复，也不留可转借的身份。
const String kLegacyFlagName = 'legacy.flag';
const String kLegacyFlagYes = 'v1:legacy=1';
const String kLegacyFlagNo = 'v1:legacy=0';

class LegacyGate {
  LegacyGate({
    required this.supportDir,
    required this.dbExists,
    File? flagFile,
  }) : flagFile = flagFile ?? File('${supportDir.path}/$kLegacyFlagName');

  /// 应用私有目录（`path_provider` 的 support 目录，非 DB 目录）。
  final Directory supportDir;

  /// **只判存在，不开库**；注入以便单测断言「导入路径没有调用它」。
  final Future<bool> Function() dbExists;

  final File flagFile;

  static bool isLegacy(String? raw) => raw == kLegacyFlagYes;

  Future<String?> readRaw() async {
    try {
      if (!await flagFile.exists()) return null;
      final raw = (await flagFile.readAsString()).trim();
      return raw.isEmpty ? null : raw;
    } catch (_) {
      // 读失败按「没有」处理：下一条路径会重新判一次，不会把老用户锁死。
      return null;
    }
  }

  /// 首启判据：已有值直接采用、**永不重写**；无值才探一次 DB 文件。
  Future<String> bootstrap() async {
    final cur = await readRaw();
    if (cur != null) return cur;
    final exists = await dbExists();
    final v = exists ? kLegacyFlagYes : kLegacyFlagNo;
    await _write(v);
    return v;
  }

  // 1.10.1（P0-1）：这里原有一个 `adoptFromImport`，会把备份件里的 `legacy=1`
  // 写回本机。那只证明了「文件来自老用户」，不证明「这台机器就是老用户的」——
  // 等于把 ¥68 的墙交给一份 JSON。方法已删除；导入通道只读件、不写身份。
  // 需要恢复全量的老用户走人工发码（免费 PRO 码），由人确认，不由文件确认。

  Future<void> _write(String v) async {
    try {
      await supportDir.create(recursive: true);
      await flagFile.writeAsString(v, flush: true);
    } catch (_) {
      // 写失败不影响启动；下次首启会再判一次。
    }
  }
}

/// 生产装配：support 目录放标记，DB 路径只做存在性检查。
Future<LegacyGate> openLegacyGate() async {
  final support = await getApplicationSupportDirectory();
  return LegacyGate(
    supportDir: support,
    dbExists: () async {
      try {
        final dir = await getDatabasesPath();
        return await File('$dir/chunkspoke.db').exists();
      } catch (_) {
        return false;
      }
    },
  );
}
