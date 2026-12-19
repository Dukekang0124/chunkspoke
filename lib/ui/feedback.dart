import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/loaders.dart';
import '../services/voice/unified_voice_service.dart';
import '../services/voice/voice_descriptor.dart';
import 'copy_morph.dart';
import 'motion.dart';
import 'sheet.dart';
import 'theme.dart';
import 'tts_dialogs.dart';

/// 最小反馈：对=轻快系统音（受设置页「音效」开关控制，B7）；错=中等振动（M1 起统一过闸）。
void chimeCorrect([BuildContext? context]) {
  if (context != null) {
    final p = Provider.of<ProgressService>(context, listen: false);
    if (!p.soundOn) return;
  }
  SystemSound.play(SystemSoundType.click);
}

/// M1：震动统一走 [MotionPolicy.hapticsOn]（省电模式关闭）。
void buzzWrong(BuildContext context) => Motion.of(context).wrong();

/// 反馈邮箱（A7：会话收尾页 + 设置页双入口）。
const String kFeedbackEmail = 'chunkspoke.feedback@gmail.com';

/// 调起系统邮件客户端（mailto）。
Future<void> openFeedbackEmail() async {
  final uri = Uri(
    scheme: 'mailto',
    path: kFeedbackEmail,
    query: 'subject=ChunkSpoke 反馈',
  );
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// 复制反馈邮箱到剪贴板。
Future<void> copyFeedbackEmail() async {
  await Clipboard.setData(const ClipboardData(text: kFeedbackEmail));
}

/// S1-B：业务层统一发声助手。
///
/// 调用方不再持有 TtsService；发声只经 UnifiedVoiceService。
/// TtsService 仅在失败对话框中承担诊断信息，不参与发声决策。
Future<bool> speakUnified(
  BuildContext context,
  String text, {
  VoicePurpose purpose = VoicePurpose.dynamicSpeech,
}) async {
  final voice = Provider.of<UnifiedVoiceService>(context, listen: false);
  final result = await voice.speak(text, purpose: purpose);
  return result.ok;
}

/// 顺序朗读（词块联动/导入文章）：S1-C 分叉保留在服务内部，但入口统一。
Future<bool> speakAndWaitUnified(
  BuildContext context,
  String text, {
  VoicePurpose purpose = VoicePurpose.dynamicSpeech,
}) async {
  final result = await Provider.of<UnifiedVoiceService>(context, listen: false)
      .speakAndWait(text, purpose: purpose);
  return result.ok;
}

/// 统一停止当前语音播放。
Future<void> stopUnified(BuildContext context) =>
    Provider.of<UnifiedVoiceService>(context, listen: false).stop();

/// 静默朗读（自动播放场景）：失败不弹模态框；仅 dev 测试音源（S4）
/// 失败时用 SnackBar 给出具体原因，避免自动播放被修复框打断。
Future<bool> speakUnifiedNotice(
  BuildContext context,
  String text, {
  VoicePurpose purpose = VoicePurpose.dynamicSpeech,
  double? rate,
}) async {
  final voice = Provider.of<UnifiedVoiceService>(context, listen: false);
  final result = await voice.speak(text, purpose: purpose, rate: rate);
  if (!result.ok && context.mounted && voice.devTestVoiceActive) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      content: Text(result.message ?? '当前音色无法播放'),
      duration: const Duration(seconds: 3),
    ));
  }
  return result.ok;
}

/// 播放 TTS，失败时弹可操作对话框（去设置 / 去下载 / 取消）。
/// 旧版只用 SnackBar 报裸错误，用户无法修复；现按统一服务结果说明原因并给出入口。
Future<void> speakOrHint(
  BuildContext context,
  String text, {
  VoicePurpose purpose = VoicePurpose.dynamicSpeech,
}) async {
  final voice = Provider.of<UnifiedVoiceService>(context, listen: false);
  final tts = Provider.of<TtsService>(context, listen: false);
  final result = await voice.speak(text, purpose: purpose);
  if (!result.ok && context.mounted) {
    await showTtsFixDialog(
      context,
      tts,
      detail: result.message ?? result.errorCode.name,
      errorCode: result.errorCode,
      failureKind: result.failureKind,
    );
  }
}

/// 反馈入口（A7）：底部弹层提供「发邮件 / 复制邮箱」双方式。
/// M1：浮层入场统一走 [showAppSheet]，复制反馈改为按钮原地变勾（不再弹 SnackBar）。
void showFeedbackSheet(BuildContext context) {
  showAppSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const AppSheetTitle('反馈与建议', subtitle: '发邮件或复制邮箱，我们都会认真看'),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(backgroundColor: kPrimary),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      openFeedbackEmail();
                    },
                    icon: Icon(Icons.mail_outline, color: kOnPrimary),
                    label: Text('发邮件',
                        style: TextStyle(color: kOnPrimary)),
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Align(
                    alignment: Alignment.center,
                    child: CopyMorphButton(
                      copy: copyFeedbackEmail,
                      label: '复制邮箱',
                      variant: CopyMorphVariant.filled,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
