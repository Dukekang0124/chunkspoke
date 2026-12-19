import 'package:flutter/material.dart';

import '../screens/settings.dart';
import '../services/loaders.dart';
import '../services/tts_native.dart';
import '../services/voice/unified_voice_backend.dart';
import 'sheet.dart';
import 'theme.dart';

/// 安装语音引擎的商店检索入口（国内厂商商店优先，Google TTS 备选）。
const List<({String name, String query, String note})> kTtsEngines = [
  (
    name: '讯飞语记',
    query: '讯飞语记',
    note: '国内应用商店可下载；安装后在系统语音设置里选为首选引擎',
  ),
  (
    name: 'Google 语音合成',
    query: 'Google 语音合成',
    note: '英文语音自然；Google Play 或浏览器搜索安装',
  ),
];

Future<void> openTtsSettings(BuildContext context) async {
  final ok = await TtsNative.openSettings();
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text('无法打开系统语音设置，请手动进入：设置 → 系统 → 语言和输入法 → 文字转语音输出'),
      duration: Duration(seconds: 4),
    ));
  }
}

/// 商店检索底部弹层：两个可下载的语音引擎，逐项跳转。
Future<void> showTtsStoreSheet(BuildContext context) async {
  await showAppSheet<void>(
    context: context,
    backgroundColor: kCard,
    builder: (sheetCtx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('安装语音引擎（二选一）',
                style: TextStyle(
                    color: kText,
                    fontSize: 17,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text('安装后回到 ChunkSpoke，点「重新检测」即可。',
                style: TextStyle(color: kTextMuted, fontSize: 13)),
            const SizedBox(height: 10),
            for (final e in kTtsEngines)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.download_rounded, color: kPrimary),
                title: Text(e.name,
                    style: TextStyle(color: kText, fontSize: 15)),
                subtitle: Text(e.note,
                    style: TextStyle(
                        color: kTextMuted, fontSize: 12)),
                trailing: Icon(Icons.open_in_new,
                    size: 16, color: kTextFaint),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final ok = await TtsNative.openStore(e.query);
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text('未找到应用商店，请在浏览器搜索「${e.name}」'),
                      duration: const Duration(seconds: 3),
                    ));
                  }
                },
              ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    ),
  );
}

/// 统一语音错误码是否属于「音色授权 / 资源」问题，而不是系统 TTS 引擎问题。
///
/// 这类失败不能引导用户去装系统语音引擎；那既修不好，也容易诱导静默换声。
///
/// 关键：[UnifiedVoiceErrorCode.backendFailure] 也必须算作「音色问题」——
/// S4（Edge 在线音色）的播放/网络/令牌失败全部经此码返回，它**不是**系统 TTS
/// 引擎故障。旧实现把它漏掉，导致 S4 播放失败时错误引导用户装/切系统引擎。
bool isVoiceIssue(UnifiedVoiceErrorCode? code) =>
    code == UnifiedVoiceErrorCode.pendingLicense ||
    code == UnifiedVoiceErrorCode.resourceUnavailable ||
    code == UnifiedVoiceErrorCode.unsupportedVoice ||
    code == UnifiedVoiceErrorCode.notInitialized ||
    code == UnifiedVoiceErrorCode.backendFailure ||
    code == UnifiedVoiceErrorCode.backendUnavailable;

/// 统一语音错误码对应的显式原因。只说明状态，不承诺自动切换或替用户授权。
({String title, String reason}) voiceIssueMessage(UnifiedVoiceErrorCode code) {
  if (code == UnifiedVoiceErrorCode.pendingLicense) {
    return (
      title: '音色授权待确认',
      reason: '当前音色尚未取得正式授权，按产品规则不能播放。'
          '不会自动换成其他声音；学习内容和进度不受影响。'
    );
  }
  if (code == UnifiedVoiceErrorCode.resourceUnavailable) {
    return (
      title: '音色资源尚未就绪',
      reason: '音色资源尚未下载或校验未通过。请在设置页的「全局音色」卡查看详情或重试；'
          '不会自动换成其他声音。'
    );
  }
  if (code == UnifiedVoiceErrorCode.unsupportedVoice) {
    return (
      title: '当前音色不可用',
      reason: '该音色不在目录中、尚未启用或没有可用引擎绑定。'
          '请到设置页选择可用的音色，不会自动换成其他声音。'
    );
  }
  return (
    title: '语音配置尚未就绪',
    reason: '全局音色配置还在初始化，请稍后重试。不会自动换成其他声音。'
  );
}

/// 后端（含 S4 Edge 在线音色）失败的细分提示。
///
/// 必须与真实故障对应：网络 / 认证令牌 / 合成 / 音频加载 / 播放中断。
/// 绝不引导用户去装或切换 Android 系统语音引擎——S4 发声不经过系统 TTS。
({String title, String reason}) backendFailureMessage(String? kind) => switch (kind) {
      's4_network' => (
        title: '当前没有网络，声音没能播放',
        reason: '指定音色需要联网实时合成。请确认网络可用后重试；'
            '不会自动换成其他声音，学习内容和进度不受影响。'
      ),
      's4_timeout' => (
        title: '语音合成超时',
        reason: '网络响应较慢，声音合成超时。请稍后重试或换个网络环境；'
            '不会自动换成其他声音。'
      ),
      's4_auth' => (
        title: '语音认证暂时失败',
        reason: '在线语音服务的临时凭据校验未通过。请稍后重试；'
            '不会自动换成其他声音。'
      ),
      's4_synthesis' => (
        title: '声音没能合成',
        reason: '语音服务没有返回可用音频。请稍后重试；'
            '不会自动换成其他声音。'
      ),
      's4_load' => (
        title: '音频加载失败',
        reason: '声音已生成，但播放器没能加载音频。请重试；'
            '若反复失败可重启应用。不会自动换成其他声音。'
      ),
      's4_interrupted' => (
        title: '播放被中断',
        reason: '刚才的播放被新的操作打断了。请再点一次播放；'
            '不会自动换成其他声音。'
      ),
      _ => (
        title: '声音暂时没能播放',
        reason: '当前音色这次没能发声。请点播放重试；'
            '若持续失败可到设置页查看音色状态，不会自动换成其他声音。'
      ),
    };

/// 朗读失败的可操作对话框（替代旧 SnackBar 裸提示）：
/// 音色/资源失败引导到设置页音色卡；系统引擎失败仍给去下载/去设置。
Future<void> showTtsFixDialog(
  BuildContext context,
  TtsService tts, {
  String? detail,
  UnifiedVoiceErrorCode? errorCode,
  String? failureKind,
}) async {
  final voiceIssue = isVoiceIssue(errorCode);
  if (voiceIssue) {
    // S4 后端失败按细分原因给出可操作提示，且与系统 TTS 引擎彻底解耦。
    final msg = (errorCode == UnifiedVoiceErrorCode.backendFailure ||
            errorCode == UnifiedVoiceErrorCode.backendUnavailable)
        ? backendFailureMessage(failureKind)
        : voiceIssueMessage(errorCode!);
    await _showFixDialog(
      context,
      title: msg.title,
      reason: msg.reason,
      detail: detail,
      diagnostic: failureKind ?? errorCode?.name ?? 'voice_issue',
      voiceIssue: true,
    );
    return;
  }
  final status = tts.status;
  final String title;
  final String reason;
  switch (status) {
    case TtsStatus.noEngine:
      title = '未检测到语音引擎';
      reason = '当前设备没有可用的语音合成引擎，朗读按钮不会有声音。'
          '安装一个语音引擎即可恢复，学习进度和录音判定不受影响。';
    case TtsStatus.noEnglish:
      title = '语音引擎缺少英文语音';
      reason = '已找到语音引擎，但没有可用的英文语音数据。'
          '请在系统语音设置中安装英文语音包，或安装其他语音引擎后重试。';
    case TtsStatus.error:
      title = '语音检测未完成';
      reason = '系统语音服务暂时没有响应。请稍后重试，或打开系统语音设置检查首选引擎。';
    case TtsStatus.unknown:
    case TtsStatus.ready:
      title = '语音暂时没能播放';
      reason = '系统语音引擎没有响应。可打开系统语音设置检查首选引擎，'
          '或安装/切换其他语音引擎后重试。';
  }
  await _showFixDialog(
    context,
    title: title,
    reason: reason,
    detail: detail,
    diagnostic: tts.diagnostic,
    voiceIssue: false,
  );
}

Future<void> _showFixDialog(
  BuildContext context, {
  required String title,
  required String reason,
  required String? detail,
  required String diagnostic,
  required bool voiceIssue,
}) async {
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dialogCtx) => AlertDialog(
      backgroundColor: kCard,
      icon: Icon(Icons.volume_off_rounded, color: kPrimary, size: 30),
      title: Text(title,
          textAlign: TextAlign.center,
          style: TextStyle(color: kText, fontSize: 18)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(reason,
              style: TextStyle(
                  color: kTextSecondary, fontSize: 14, height: 1.45)),
          if (detail != null && detail.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(detail,
                style: TextStyle(
                    color: kPrimary, fontSize: 12, height: 1.4)),
          ],
          const SizedBox(height: 10),
          Text('诊断码：$diagnostic',
              style: TextStyle(color: kTextFaint, fontSize: 11)),
        ],
      ),
      actionsAlignment: MainAxisAlignment.spaceBetween,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogCtx).pop(),
          child: Text('取消', style: TextStyle(color: kTextMuted)),
        ),
        if (voiceIssue)
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: kPrimary),
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const SettingsScreen()),
              );
            },
            child: Text('去音色设置', style: TextStyle(color: kOnPrimary)),
          )
        else ...[
          TextButton(
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              showTtsStoreSheet(context);
            },
            child: Text('去下载', style: TextStyle(color: kPrimary)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: kPrimary),
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              openTtsSettings(context);
            },
            child: Text('去设置', style: TextStyle(color: kOnPrimary)),
          ),
        ],
      ],
    ),
  );
}
