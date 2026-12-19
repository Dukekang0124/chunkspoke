import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/app_env.dart';
import '../services/clip_linkage.dart';
import '../services/cefr_mapping.dart';
import '../services/loaders.dart';
import '../services/update/update_service.dart';
import '../services/update/update_flow.dart';
import '../services/llm_provider.dart';
import '../services/llm_config.dart';
import '../services/hd_voice.dart';
import '../services/hd_voice_engine.dart';
import '../services/hd_voice_types.dart';
import '../services/voice/dev_voice_test.dart';
import '../services/voice/s4_voice_service.dart';
import '../services/voice/unified_voice_service.dart';
import '../services/voice/voice_catalog.dart';
import '../services/voice/voice_pack_resources.dart';
import '../services/voice/voice_settings.dart';
import '../services/voice_bench.dart';
import '../services/vosk_engine.dart';
import '../services/vosk_model.dart';
import '../services/zipformer_asr.dart';
import '../services/tts_voice.dart';
import '../services/notification_service.dart';
import '../services/recording.dart';
import '../services/review_notify.dart';
import '../services/license_state.dart';
import '../services/license_code.dart' show kFreeLevelCount;
import '../models/content_pack.dart' show ContentPack, Level;
import '../ui/sheet.dart';
import '../ui/permission_preprompt.dart';
import '../ui/theme.dart';
import '../ui/theme_card.dart';
import '../ui/feedback.dart';
import '../ui/global_voice_card.dart';
import 'ai_coach_screen.dart';
import 'data_backup.dart';
import 'diagnostics.dart';
import 'legal_screen.dart';
import 'license_activate.dart';
import 'listening_debug.dart';
import 'tts_guide.dart';

const bool _kListeningPreview = bool.fromEnvironment('LISTENING_PREVIEW');
const bool _kVoiceBench = bool.fromEnvironment('VOICE_BENCH');

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _key;
  late final TextEditingController _region;
  // 自定义 LLM 层
  late final TextEditingController _customUrl;
  late final TextEditingController _customModel;
  late final TextEditingController _customKey;
  bool _customOn = false;
  String _presetId = glmPreset.id;
  bool _testing = false;
  String? _testMsg;
  bool? _testOk;
  String _ver = '1.0.0';
  EngineState _engineState = EngineState.unknown;
  bool _notifOn = false;
  bool _reviewNotifOn = false;
  int _notifHour = 20;
  int _notifMinute = 0;
  bool _soundOn = true; // B7：音效开关（震动跟随系统，无独立开关）
  bool _aiNetOn = true; // 隐私：AI 联网点评开关（关闭后自由造句只用本机规则引擎）
  TtsStatus _ttsStatus = TtsStatus.unknown; // 语音朗读检测状态（可从这里再次修复）
  String? _previewingVoiceId;
  Map<String, int> _voiceSizes = const {};
  String _voiceSig = '';
  bool _benchRunning = false;

  /// 词块联动：阈值（设置页即时保存）+ 当前已收录句子数（只读展示）。
  int _clipThreshold = kClipThresholdDefault;
  int _clipSentences = 0;

  @override
  void initState() {
    super.initState();
    final p = Provider.of<ProgressService>(context, listen: false);
    _key = TextEditingController(text: p.azureKey ?? '');
    _region = TextEditingController(text: p.azureRegion ?? '');
    _customOn = p.customLlmEnabled;
    _customUrl = TextEditingController(text: p.customLlmUrl ?? '');
    _customModel = TextEditingController(text: p.customLlmModel ?? '');
    _customKey = TextEditingController(text: p.customLlmKey ?? '');
    // 回显时判断用户当初走的是哪个预设：智谱地址（或留空）算 GLM，其它算自定义。
    final u = (p.customLlmUrl ?? '').trim();
    _presetId = (u.isEmpty || u == glmPreset.baseUrl) ? glmPreset.id : customPreset.id;
    _notifOn = p.notifEnabled;
    _reviewNotifOn = p.reviewNotifEnabled;
    _notifHour = p.notifHour;
    _notifMinute = p.notifMinute;
    _soundOn = p.soundOn;
    _aiNetOn = p.aiNetOn;
    // 词块联动阈值（只读一次；失败保持默认，不阻塞设置页）。
    loadClipLinkage(p.database).then((st) {
      if (!mounted) return;
      setState(() {
        _clipThreshold = st.threshold;
        _clipSentences = st.sentenceCount;
      });
    }).catchError((_) {});
    final tts = Provider.of<TtsService>(context, listen: false);
    _ttsStatus = tts.status;
    if (_ttsStatus == TtsStatus.unknown) {
      tts.init().then((_) {
        if (mounted) setState(() => _ttsStatus = tts.status);
      }).catchError((_) {});
    }
    // 异步初始化全部兜底：失败不阻塞设置页渲染，更不允许未捕获异常（P0 加固）。
    UpdateService().local().then((v) {
      if (mounted) setState(() => _ver = v.versionName);
    }).catchError((_) {
      // 本地版本读取失败 → 保持默认显示，不阻塞。
    });
    // 设置页零资产读取：仅用内存标志 + 磁盘目录存在性推断引擎状态，
    // 绝不触发 41MB 模型加载（避免低端机内存尖峰退桌面，P0 根因设计移除）。
    SpeechEngine.modelOnDisk().then((onDisk) {
      if (!mounted) return;
      setState(() => _engineState = SpeechEngine.instance.isLoaded
          ? EngineState.ready
          : onDisk
              ? EngineState.ready
              : EngineState.unknown);
    }).catchError((_) {
      // 目录检查失败 → 退回未知，不阻塞设置页。
      if (mounted) setState(() => _engineState = EngineState.unknown);
    });
    // ASR-191：增强识别只读清单/开关/磁盘存在性，不加载模型（卡片自己监听刷新）。
    EnhancedAsrService.instance.refresh().catchError((_) {});
  }

  @override
  void dispose() {
    _key.dispose();
    _region.dispose();
    _customUrl.dispose();
    _customModel.dispose();
    _customKey.dispose();
    super.dispose();
  }

  void _save() {
    final p = Provider.of<ProgressService>(context, listen: false);
    final k = _key.text.trim();
    final r = _region.text.trim();
    p.setAzureKey(k.isEmpty ? null : k);
    p.setAzureRegion(r.isEmpty ? null : r);
    // 自定义 LLM 层
    p.setCustomLlmEnabled(_customOn);
    p.setCustomLlmUrl(
        _customUrl.text.trim().isEmpty ? null : _customUrl.text.trim());
    p.setCustomLlmModel(
        _customModel.text.trim().isEmpty ? null : _customModel.text.trim());
    p.setCustomLlmKey(
        _customKey.text.trim().isEmpty ? null : _customKey.text.trim());
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已保存'), duration: Duration(seconds: 1)),
    );
  }

  Future<void> _testConnection() async {
    // 单飞（1.5.8.1）：同一时刻最多一个测试请求在途，连点不会打出一串 429。
    if (_testing) return;
    final p = Provider.of<ProgressService>(context, listen: false);
    // 记录测试前的配置，失败时回滚，避免把自定义层留在「已启用但不可用」状态（S11）。
    final prevEnabled = p.customLlmEnabled;
    final prevUrl = p.customLlmUrl;
    final prevModel = p.customLlmModel;
    final prevKey = p.customLlmKey;
    final newUrl =
        _customUrl.text.trim().isEmpty ? null : _customUrl.text.trim();
    final newModel =
        _customModel.text.trim().isEmpty ? null : _customModel.text.trim();
    final newKey =
        _customKey.text.trim().isEmpty ? null : _customKey.text.trim();
    // 先落地当前自定义字段，再测试（不弹保存提示，仅验证连通性）。
    await p.setCustomLlmEnabled(true);
    await p.setCustomLlmUrl(newUrl);
    await p.setCustomLlmModel(newModel);
    await p.setCustomLlmKey(newKey);
    setState(() {
      _testing = true;
      _testMsg = null;
      _testOk = null;
    });
    final r = await LlmProvider(p).testCustom();
    if (!r.ok) {
      await p.setCustomLlmEnabled(prevEnabled);
      await p.setCustomLlmUrl(prevUrl);
      await p.setCustomLlmModel(prevModel);
      await p.setCustomLlmKey(prevKey);
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testOk = r.ok;
      _testMsg = r.ok ? '已连接：${r.reason}' : r.reason;
      // 只回滚落库配置，不回滚界面上的开关：否则「开启→填 Key→测试」这一常用路径
      // 会在结果出来前把整段折叠掉，用户看不到 401/429/超时那一行分类提示。
    });
  }

  /// 切换服务商预设：GLM 直接带出官方地址与默认模型，用户只需粘 Key。
  void _applyPreset(LlmPreset pr) {
    setState(() {
      _presetId = pr.id;
      if (pr.id == glmPreset.id) {
        _customUrl.text = pr.baseUrl;
        _customModel.text = pr.model;
      } else {
        _customUrl.clear();
        _customModel.clear();
      }
      _testMsg = null;
      _testOk = null;
    });
  }

  Future<void> _showGlmKeyGuide() async {
    final style = TextStyle(color: kTextSecondary, fontSize: 13, height: 1.55);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kBg,
        title: Text('三分钟填 GLM Key', style: TextStyle(color: kText)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('1. 手机或电脑浏览器打开 open.bigmodel.cn，注册并登录。', style: style),
              const SizedBox(height: 8),
              Text('2. 进入「API Keys」→「新建 API Key」，复制生成的 Key（形如 xxxx.yyyy，通常只显示一次）。',
                  style: style),
              const SizedBox(height: 8),
              Text('3. 回到本页：服务商选「智谱 GLM」，把 Key 粘进 API Key 框（地址与模型已自动填好）。',
                  style: style),
              const SizedBox(height: 8),
              Text('4. 点「测试连接」，显示「已连接：glm-4.7-flash」即成功；之后在 AI 助手里用即可。',
                  style: style),
              const SizedBox(height: 12),
              Text('说明：Key 只存本机（Android Keystore 加密），不上传、不进日志；额度与计费以智谱官方为准，本应用不代收费用。',
                  style: TextStyle(color: kTextFaint, fontSize: 11, height: 1.5)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('知道了', style: TextStyle(color: kPrimary)),
          ),
        ],
      ),
    );
  }

  Future<void> _clearCustom() async {
    final p = Provider.of<ProgressService>(context, listen: false);
    await p.clearCustomLlm();
    if (!mounted) return;
    _customUrl.clear();
    _customModel.clear();
    _customKey.clear();
    setState(() {
      _customOn = false;
      _testMsg = null;
      _testOk = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
          content: Text('已清除自定义配置，未填 Key 时仅用规则点评'),
          duration: Duration(seconds: 2)),
    );
  }

  Future<void> _checkUpdate() async {
    // 统一走更新全流程：弹窗 → 下载 → SHA-256 校验 → 安装 / 权限引导。
    await runUpdateFlow(context);
  }

  Future<void> _toggleNotif(bool v) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    if (v) {
      final ok = await ensureNotificationsWithPreprompt(context);
      if (!ok) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('通知权限被拒绝，请在系统设置中开启'),
              duration: Duration(seconds: 2)),
        );
      }
      await NotificationService.instance
          .scheduleDaily(_notifHour, _notifMinute);
    } else {
      await NotificationService.instance.cancelDaily();
    }
    await p.setNotifEnabled(v);
    if (!mounted) return;
    setState(() => _notifOn = v);
  }

  /// 到期复习提醒：独立开关，按资产引擎的最早到期重排/取消。
  Future<void> _toggleReviewNotif(bool v) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    if (v) {
      final ok = await ensureNotificationsWithPreprompt(context);
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('通知权限被拒绝，请在系统设置中开启'),
              duration: Duration(seconds: 2)),
        );
      }
    }
    await p.setReviewNotifEnabled(v);
    await syncReviewReminder(p);
    if (!mounted) return;
    setState(() => _reviewNotifOn = v);
  }

  Future<void> _pickNotifTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _notifHour, minute: _notifMinute),
    );
    if (picked == null) return;
    if (!mounted) return;
    final p = Provider.of<ProgressService>(context, listen: false);
    await p.setNotifTime(picked.hour, picked.minute);
    if (_notifOn) {
      await NotificationService.instance
          .scheduleDaily(picked.hour, picked.minute);
    }
    if (!mounted) return;
    setState(() {
      _notifHour = picked.hour;
      _notifMinute = picked.minute;
    });
  }

  /// AI 助手入口：常驻显示，依据当前生效服务展示状态（不再因无 Key 隐藏）。
  Widget _aiCoachEntry(BuildContext context) {
    final p = Provider.of<ProgressService>(context, listen: false);
    final provider = LlmProvider(p);
    final String status;
    final Color statusColor;
    if (provider.customEnabled) {
      status = '已开启（${p.customLlmModel ?? glmPreset.model}）';
      statusColor = kUnlocked;
    } else {
      status = '本地统计模式（未配置 AI，可在高级中填 GLM Key）';
      statusColor = kTextMuted;
    }
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kPrimary.withValues(alpha: 0.4)),
      ),
      // Material(transparency)：DecoratedBox 背景色与 ListTile 之间的 Material 锚点
      // （tileColor 不足以消除「水波纹不可见」断言）。
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.auto_awesome, color: kPrimary),
          title: Text('AI 助手', style: TextStyle(color: kText)),
          subtitle:
              Text(status, style: TextStyle(color: statusColor, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const AiCoachScreen()),
          ),
        ),
      ),
    );
  }

  /// 1.5.10（#209）· 数据备份入口：JSON 导出/导入（合并）。
  Widget _backupEntry(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kPrimary.withValues(alpha: 0.4)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.save_alt, color: kPrimary),
          title: Text('数据备份', style: TextStyle(color: kText)),
          subtitle: Text('导出/导入 JSON：词块进度、学习记录、设置；只在本机',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const DataBackupScreen()),
          ),
        ),
      ),
    );
  }

  /// 1.6.0（LIC-1）· G-7：授权状态的**唯一可见出口**（设置页不看地图也能查）。
  Widget _licenseCard(BuildContext context) {
    final lic = Provider.of<LicenseState?>(context, listen: true);
    final content = Provider.of<ContentPack?>(context, listen: false);
    int countOf(Iterable<Level> lv) => lv.fold(0, (s, l) => s + l.chunks.length);
    // 内容包尚未加载时的占位数（1.8.0 起 = 生存 S0 + A–F / 全部 21 关）。
    final freeChunks = content == null
        ? 167
        : countOf(content.levels.take(kFreeLevelCount));
    final totalChunks =
        content == null ? 517 : countOf(content.levels);

    final bool unlocked = lic?.hasFullAccess ?? false;
    final String title;
    final String subtitle;
    if (lic != null && lic.isPro) {
      final tail = lic.tail.isEmpty ? '****' : '****${lic.tail}';
      final verify = lic.verifyState == kVerifyUnverified
          ? '（离线激活，联网后自动复核）'
          : lic.verifyState == kVerifyRejected
              ? '（已被停用）'
              : '';
      title = '专业版 · 已激活$verify';
      subtitle = '码尾 $tail · G–T 不需要解锁码（共 $totalChunks 块，按进度解锁）';
    } else if (unlocked) {
      // legacy = 1：1.5.10 之前就在用的老用户，终身全量。
      title = '老用户 · 全量权益';
      subtitle = 'G–T 不需要解锁码（共 $totalChunks 块，按进度解锁）';
    } else {
      title = '专业版';
      // 1.8.1（任务书 §四）：未激活时把价格摆到卡片上，点卡片先看怎么买而不是先要码。
      // 换行是刻意的：trailing 占掉右侧宽度后，「永久买断」会被拦腰折断（永/久买断），
      // 与其靠字宽去赌，不如把价格整行放在第二行。
      subtitle =
          '免费可用 生存 S0 + A–F（$freeChunks/$totalChunks 块）\n限时价 ¥$kEarlyBirdPrice · 一次买断';
    }

    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: unlocked
                ? kUnlocked.withValues(alpha: 0.45)
                : kPrimary.withValues(alpha: 0.4)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(unlocked ? Icons.workspace_premium : Icons.lock_outline,
              color: unlocked ? kUnlocked : kPrimary),
          title: Text(title, style: TextStyle(color: kText)),
          subtitle: Text(subtitle,
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: unlocked
              ? Icon(Icons.arrow_forward_ios,
                  size: 16, color: kTextFaint)
              : Text('¥$kEarlyBirdPrice 解锁',
                  style: TextStyle(
                      color: kPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600)),
          // 已激活 → 看详情/换绑；未激活 → 先弹购买说明（任务书 §四）。
          onTap: lic == null
              ? null
              : () {
                  if (unlocked) {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const LicenseActivateScreen()),
                    );
                  } else {
                    showWechatPurchaseSheet(context);
                  }
                },
        ),
      ),
    );
  }

  /// 识别引擎状态可见：就绪 / 首次开口自动加载（轻量，零资产）/ 初始化失败。
  Widget _engineRow() {
    final (text, color) = switch (_engineState) {
      EngineState.ready => ('识别引擎：离线引擎已就绪（Vosk）', kUnlocked),
      EngineState.failed => ('识别引擎初始化失败，重启应用或反馈', kError),
      EngineState.downloading => ('识别引擎：正在下载离线模型…', kTextMuted),
      EngineState.extracting => ('识别引擎：正在解压离线模型…', kTextMuted),
      EngineState.loading => ('识别引擎：准备中…', kTextMuted),
      EngineState.unknown => ('识别引擎：首次使用需下载离线模型', kTextMuted),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(
            _engineState == EngineState.ready
                ? Icons.graphic_eq
                : _engineState == EngineState.failed
                    ? Icons.error_outline
                    : Icons.hourglass_empty,
            color: color,
            size: 18,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(text, style: TextStyle(color: color, fontSize: 13)),
          ),
        ],
      ),
    );
  }

  /// ASR-191 · 增强识别（sherpa-onnx zipformer 20M，可选第二后端）。
  /// 默认仍是 Vosk；这里只负责下载/开关/切回，不改变跟读与评测的受限解码路径。
  Widget _asrEnhanceCard() {
    final svc = EnhancedAsrService.instance;
    return AnimatedBuilder(
      animation: svc,
      builder: (context, _) {
        final installed = svc.installed;
        final enabled = svc.enabled;
        final busy = svc.busy;
        final color = enabled ? kUnlocked : kTextMuted;
        String subtitle;
        if (busy &&
            svc.phase == ModelPhase.downloading &&
            svc.progressTotal > 0) {
          final pct =
              (svc.progressReceived * 100 ~/ svc.progressTotal).clamp(0, 100);
          subtitle = '正在下载增强模型 $pct%';
        } else if (busy) {
          subtitle = '正在准备增强引擎…';
        } else if (enabled) {
          subtitle = '已启用（实验）· 开放识别优先，失败自动回落 Vosk';
        } else if (installed) {
          subtitle = '已下载 · 当前仍用 Vosk，可随时切回';
        } else {
          subtitle = '可选增强 · 模型 ${svc.modelSizeLabel} · 不下载不占空间';
        }
        return Container(
          decoration: BoxDecoration(
            color: kBg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                leading: Icon(Icons.auto_awesome, color: color, size: 20),
                title: Text('增强识别（实验）',
                    style: TextStyle(color: kText, fontSize: 14)),
                subtitle:
                    Text(subtitle, style: TextStyle(color: color, fontSize: 12)),
                trailing: installed
                    ? Switch(
                        value: enabled,
                        activeThumbColor: kPrimary,
                        onChanged: busy
                            ? null
                            : (v) async {
                                final ok = await svc.setEnabled(v);
                                if (!ok && context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(svc.lastError ??
                                          '操作失败，已保持默认 Vosk'),
                                      duration: const Duration(seconds: 2),
                                    ),
                                  );
                                }
                              },
                      )
                    : null,
              ),
              if (!installed)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '需下载模型；默认不启用，开启后只影响开放式识别。',
                          style:
                              TextStyle(color: kTextMuted, fontSize: 12),
                        ),
                      ),
                      TextButton(
                        onPressed: busy
                            ? null
                            : () async {
                                final ok = await svc.downloadAndEnable();
                                if (!ok && context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(svc.lastError ??
                                          '下载失败，已保持默认 Vosk'),
                                      duration: const Duration(seconds: 3),
                                    ),
                                  );
                                }
                              },
                        child: Text(busy ? '处理中…' : '下载并启用'),
                      ),
                    ],
                  ),
                ),
              if (svc.lastError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(svc.lastError!,
                      style: TextStyle(color: kError, fontSize: 12)),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 语音朗读状态 + 修复入口：跳过后仍可从这里重新检测/打开引导。
  Widget _ttsRow(BuildContext context) {
    final tts = Provider.of<TtsService>(context, listen: false);
    final (text, color) = tts.hdActive
        ? ('语音朗读：自然人声（离线）', kUnlocked)
        : switch (_ttsStatus) {
            TtsStatus.ready => ('语音朗读：正常（${tts.language ?? "英文"}）', kUnlocked),
            TtsStatus.noEngine => ('语音朗读：未检测到语音引擎，点此修复', kError),
            TtsStatus.noEnglish => ('语音朗读：缺少英文语音数据，点此修复', kError),
            TtsStatus.error => ('语音朗读：检测异常，点此重试', kError),
            TtsStatus.unknown => ('语音朗读：检测中…', kTextMuted),
          };
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.record_voice_over, color: color, size: 20),
          title: Text('语音朗读（TTS）',
              style: TextStyle(color: kText, fontSize: 14)),
          subtitle: Text(text, style: TextStyle(color: color, fontSize: 12)),
          trailing: _ttsStatus == TtsStatus.ready || tts.hdActive
              ? null
              : Icon(Icons.arrow_forward_ios,
                  size: 16, color: kTextFaint),
          onTap: () async {
            if (tts.hdActive && tts.status != TtsStatus.ready) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('语音朗读正常：自然人声（全离线合成）'),
                duration: Duration(seconds: 2),
              ));
              return;
            }
            if (tts.status == TtsStatus.ready) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content:
                    Text('语音朗读正常：${tts.language ?? "英文"}（${tts.activeEngine}）'),
                duration: const Duration(seconds: 2),
              ));
              return;
            }
            final s = tts.status == TtsStatus.unknown
                ? await tts.recheck()
                : tts.status;
            if (!context.mounted) return;
            setState(() => _ttsStatus = s);
            if (s == TtsStatus.ready) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('已检测到可用的英文语音'),
                duration: Duration(seconds: 2),
              ));
              return;
            }
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => TtsGuideScreen(
                  status: s,
                  diagnostic: tts.diagnostic,
                  engine: tts.activeEngine,
                  onRecheck: () async {
                    final r = await tts.recheck();
                    if (mounted) setState(() => _ttsStatus = r);
                    return r;
                  },
                  onContinue: () async => Navigator.of(context).pop(),
                  popOnReady: true,
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// 「自然人声」组：S1-B 起不再渲染，保留代码供 S1-H 诊断区迁移。
  // ignore: unused_element
  Widget _naturalVoiceCard(BuildContext context) {
    final hd = Provider.of<HdVoiceService>(context);
    final tts = Provider.of<TtsService>(context, listen: false);
    _syncVoiceSizes(hd);
    final busy = hd.downloading || hd.deleting;
    final installed = hd.voices.where((v) => hd.isReady(v.id)).length;
    final totalBytes = _voiceSizes.values.fold<int>(0, (a, b) => a + b);
    // 系统只提供英式等非美式英文时，明确导流到真人质感美式高清包。
    final sel = tts.selectedVoice;
    final upsell = sel != null &&
        sel.isEnglish &&
        !sel.isUsEnglish &&
        !tts.hdActive;
    final target = hd.activeVoice ?? (hd.voices.isEmpty ? null : hd.voices.first);

    String subtitle;
    if (hd.active) {
      subtitle = '已启用 · ${hd.activeVoice?.label ?? "自然人声"} · 全离线合成';
    } else if (installed > 0) {
      subtitle = '已下载 $installed 个音色 · 当前使用系统发音';
    } else {
      subtitle = '真人质感 · 全离线合成 · 不发送录音';
    }

    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: upsell ? kPrimary : kBorder,
          width: upsell ? 1.2 : 1,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(Icons.record_voice_over,
                  color: kPrimary, size: 20),
              title: Text('自然人声（离线 · 美式）',
                  style: TextStyle(color: kText, fontSize: 14)),
              subtitle: Text(subtitle,
                  style: TextStyle(color: kTextMuted, fontSize: 12)),
              trailing: installed == 0
                  ? null
                  : Switch(
                      value: hd.enabled,
                      activeThumbColor: kPrimary,
                      onChanged: busy ? null : (v) => hd.setEnabled(v),
                    ),
            ),
            if (hd.engineError != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(hd.engineError!,
                    style: TextStyle(color: kError, fontSize: 12)),
              ),
            // 回落=甲：高清包加载失败时仍照常发声，但必须让用户知道听到的是
            // 系统发音，而不是以为高清仍然生效（静默回落=用户放弃的旧行为）。
            if (tts.hdFellBack)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  '高清音色本次加载失败，已自动回落到系统发音。可删除该音色后重新下载，或先关掉开关。',
                  style: TextStyle(color: kPrimary, fontSize: 12, height: 1.4),
                ),
              ),
            for (final v in hd.voices) _voiceRow(context, hd, tts, v, busy),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
              child: Text(
                installed > 0
                    ? '已安装 $installed 个音色 · 共 ${_fmtHdBytes(totalBytes)}。'
                        '切换即时生效；加载失败会自动回落到其他已安装音色。'
                    : '音色包不随安装包分发，按需下载；可随时切回系统发音。',
                style: TextStyle(
                    color: kTextFaint, fontSize: 11, height: 1.5),
              ),
            ),
            if (upsell && target != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('当前选用英式系统发音；想要真人质感美音可下载高清美式包。',
                        style: TextStyle(color: kTextMuted, fontSize: 12)),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: kPrimary,
                          foregroundColor: kOnPrimary,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        onPressed: busy
                            ? null
                            : () async {
                                if (hd.isReady(target.id)) {
                                  await hd.selectVoice(target.id);
                                } else {
                                  await _confirmHdDownload(hd, target);
                                }
                              },
                        icon: const Icon(Icons.graphic_eq, size: 18),
                        label: Text(hd.isReady(target.id)
                            ? '启用高清美音包（美式）'
                            : '下载高清美音包（美式）'),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 单个音色行：状态、体积、下载进度、试听/删除/切换。
  Widget _voiceRow(BuildContext context, HdVoiceService hd, TtsService tts,
      HdVoiceOption v, bool busy) {
    final ready = hd.isReady(v.id);
    final active = hd.isActive(v.id);
    final downloading = hd.isDownloading(v.id);
    final p = hd.progressFor(v.id);
    final err = hd.errorFor(v.id);
    final previewing = _previewingVoiceId == v.id;
    final extracting = p?.phase == ModelPhase.extracting;
    final percent = p != null && p.total > 0
        ? (p.received / p.total * 100).clamp(0.0, 100.0)
        : 0.0;
    final size = _voiceSizes[v.id] ?? v.manifest.size;

    Widget trailing;
    if (downloading) {
      trailing = const SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (ready) {
      trailing = TextButton(
        onPressed: busy || active ? null : () => hd.selectVoice(v.id),
        child: Text(
          active ? '正在使用' : '使用',
          style: TextStyle(
              color: active ? kUnlocked : kPrimary, fontSize: 12),
        ),
      );
    } else if (err != null) {
      trailing = TextButton(
        onPressed: busy ? null : () => _confirmHdDownload(hd, v, retry: true),
        child: Text('重试', style: TextStyle(color: kPrimary)),
      );
    } else {
      trailing = TextButton(
        onPressed: busy ? null : () => _confirmHdDownload(hd, v),
        child: Text('下载', style: TextStyle(color: kPrimary)),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(active ? Icons.check_circle : Icons.circle_outlined,
                  size: 16, color: active ? kPrimary : kBorderStrong),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(v.label,
                        style: TextStyle(
                            color: active ? kText : kTextSecondary,
                            fontSize: 13)),
                    const SizedBox(height: 2),
                    Text(
                      '${v.desc.isEmpty ? "真人质感" : v.desc} · ${_fmtHdBytes(size)}'
                      '${ready ? "" : " · 未下载"}',
                      style:
                          TextStyle(color: kTextFaint, fontSize: 11),
                    ),
                  ],
                ),
              ),
              trailing,
            ],
          ),
          if (downloading)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 0, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (p?.message != null) ...[
                    Text(p!.message!,
                        style:
                            TextStyle(color: kPrimary, fontSize: 12)),
                    const SizedBox(height: 6),
                  ],
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: extracting
                          ? null
                          : (p != null && p.total > 0
                              ? p.received / p.total
                              : 0.0),
                      minHeight: 6,
                      backgroundColor: kBorder,
                      color: kPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (!extracting)
                    Text(
                      '${percent.toStringAsFixed(1)}%  ·  '
                      '${_fmtHdBytes(p?.received ?? 0)} / ${_fmtHdBytes(p?.total ?? 0)}  ·  '
                      '${_fmtHdSpeed(p?.bytesPerSecond ?? 0)}  ·  剩余 ${_fmtHdEta(p?.remaining)}',
                      style:
                          TextStyle(color: kTextMuted, fontSize: 11),
                    ),
                ],
              ),
            ),
          if (err != null && !downloading)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 2, 0, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(err,
                        style:
                            TextStyle(color: kError, fontSize: 11)),
                  ),
                  if (!ready)
                    TextButton(
                      onPressed: busy ? null : () => hd.deleteVoice(v.id),
                      style: TextButton.styleFrom(
                        foregroundColor: kTextFaint,
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('清除残包',
                          style: TextStyle(fontSize: 11)),
                    ),
                ],
              ),
            ),
          if (ready && !downloading)
            Row(
              children: [
                TextButton.icon(
                  onPressed:
                      busy || previewing ? null : () => _previewHdVoice(hd, tts, v),
                  icon: previewing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.volume_up, size: 16),
                  label: Text(previewing ? '加载中…' : '试听',
                      style: const TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                    foregroundColor: kPrimary,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
                const SizedBox(width: 20),
                TextButton(
                  onPressed: busy ? null : () => _confirmHdDelete(hd, v),
                  style: TextButton.styleFrom(
                    foregroundColor: kTextFaint,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child:
                      const Text('删除', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          const SizedBox(height: 4),
        ],
      ),
    );
  }

  /// 已装音色体积：就绪集合变化时异步重算（下载/删除后自动刷新）。
  void _syncVoiceSizes(HdVoiceService hd) {
    final sig = [
      for (final v in hd.voices)
        if (hd.isReady(v.id)) v.id,
    ].join(',');
    if (sig == _voiceSig) return;
    _voiceSig = sig;
    Future(() async {
      final m = <String, int>{};
      for (final v in hd.voices) {
        if (hd.isReady(v.id)) m[v.id] = await hd.sizeOf(v.id);
      }
      if (!mounted || sig != _voiceSig) return;
      setState(() => _voiceSizes = m);
    });
  }

  Future<void> _confirmHdDownload(HdVoiceService hd, HdVoiceOption v,
      {bool retry = false}) async {
    final size = _fmtHdBytes(v.manifest.size);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        title: Text(retry ? '重新下载${v.label}' : '下载${v.label}',
            style: TextStyle(color: kText)),
        content: Text(
          '$size 左右，建议在 Wi-Fi 下下载（移动网络也可）。\n'
          '下载完成后自动切到此音色并启用，可随时切回系统发音；删除后需重新下载。',
          style: TextStyle(color: kTextSecondary, fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消', style: TextStyle(color: kTextMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('下载', style: TextStyle(color: kPrimary)),
          ),
        ],
      ),
    );
    if (ok == true) await hd.downloadVoice(v.id, retry: retry);
  }

  Future<void> _confirmHdDelete(HdVoiceService hd, HdVoiceOption v) async {
    final active = hd.isActive(v.id);
    final others =
        hd.voices.where((o) => o.id != v.id && hd.isReady(o.id)).length;
    final note = active
        ? (others > 0
            ? '删除后自动切到其他已安装音色，需要时可重新下载。'
            : '删除后立即切回系统发音，需要时可重新下载。')
        : '删除后需要时可重新下载。';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        title: Text('删除${v.label}？', style: TextStyle(color: kText)),
        content: Text(note,
            style: TextStyle(color: kTextSecondary, fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消', style: TextStyle(color: kTextMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除', style: TextStyle(color: kError)),
          ),
        ],
      ),
    );
    if (ok == true) await hd.deleteVoice(v.id);
  }

  /// dev 指定音源（S4_V1 / S4_V3）资源适配器：仅 dev flavor + CS_DEV_VOICE 时装配。
  ///
  /// S4 是云端音色（需要网络、非离线），没有本地下载包；
  /// 资源状态与失败原因全部来自 S4VoiceService 的真实记录，不伪造可用、不静默换声。
  DevVoiceResources? _devVoiceResources(BuildContext context) {
    if (!AppEnvConfig.devVoiceTestEnabled) return null;
    final s4 = s4VoiceFromContext(context);
    return s4 == null ? null : S4DevVoiceResources(s4);
  }

  /// 正式离线音色（已确认授权的 piper_vits 绑定）发音包适配器。
  ///
  /// watch HdVoiceService：下载进度 / 就绪变化直接触发整卡重建，不靠手动 setState。
  VoicePackResources _voicePackResources(BuildContext context) {
    final hd = context.watch<HdVoiceService>();
    return HdVoicePackResources(hd: hd, catalog: context.read<VoiceCatalog>());
  }

  Future<void> _previewHdVoice(
      HdVoiceService hd, TtsService tts, HdVoiceOption v) async {
    if (!hd.isActive(v.id)) await hd.selectVoice(v.id);
    if (!mounted) return;
    setState(() => _previewingVoiceId = v.id);
    final ok = await tts.speak(HdVoiceService.kAuditionText);
    if (!mounted) return;
    setState(() => _previewingVoiceId = null);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('该音色暂不可用，请删除后重新下载'),
        duration: Duration(seconds: 3),
      ));
    }
  }

  /// 真机基准入口（仅调试 / VOICE_BENCH 构建可见）：逐音色测加载、首音、RTF、内存。
  Widget _voiceBenchEntry(BuildContext context) {
    final hd = Provider.of<HdVoiceService>(context);
    final ready = hd.voices.where((v) => hd.isReady(v.id)).length;
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.speed, color: kPrimary),
          title: Text('自然人声基准（测试）',
              style: TextStyle(color: kText)),
          subtitle: Text(
            ready == 0
                ? '先下载至少一个音色'
                : '加载 / 首音 / RTF / 内存 · RTF ≤ 0.5 保留（已装 $ready 个）',
            style: TextStyle(color: kTextMuted, fontSize: 12),
          ),
          trailing: _benchRunning
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(Icons.arrow_forward_ios,
                  size: 16, color: kTextFaint),
          onTap: _benchRunning ? null : () => _runVoiceBench(hd),
        ),
      ),
    );
  }

  Future<void> _runVoiceBench(HdVoiceService hd) async {
    final ready = [
      for (final v in hd.voices)
        if (hd.isReady(v.id)) v,
    ];
    if (ready.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('请先下载至少一个音色'),
        duration: Duration(seconds: 2),
      ));
      return;
    }
    setState(() => _benchRunning = true);
    final out = <VoiceBenchResult>[];
    String? failure;
    try {
      for (final v in ready) {
        final dir = hd.modelDirFor(v.id);
        if (dir == null) continue;
        final synth = IsolateHdVitsEngine();
        try {
          out.add(await VoiceBench.run(
              synth: synth, voiceId: v.id, modelDir: dir));
        } finally {
          await synth.dispose();
        }
      }
      final path = await VoiceBench.writeResults(out);
      if (!mounted) return;
      final body = out
          .map((r) => '${r.voiceId}\n'
              '加载 ${r.loadMs} ms · 冷首音 ${r.coldFirstAudioMs} ms · '
              '热首音 ${r.warmFirstAudioMs} ms\n'
              '音频 ${r.audioSecs.toStringAsFixed(2)} s · '
              'RTF ${r.rtf.toStringAsFixed(3)} · 内存 ${r.rssMb} MB\n'
              '${r.pass ? "保留" : "淘汰（RTF > 0.5）"}')
          .join('\n\n');
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: kCard,
          title: Text('自然人声基准', style: TextStyle(color: kText)),
          content: SingleChildScrollView(
            child: Text('$body\n\n已写入：\n$path',
                style: TextStyle(
                    color: kTextSecondary, fontSize: 12, height: 1.5)),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text('好', style: TextStyle(color: kPrimary)),
            ),
          ],
        ),
      );
    } catch (e) {
      failure = '$e';
    } finally {
      if (mounted) setState(() => _benchRunning = false);
    }
    if (failure != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('基准失败：$failure'),
        duration: const Duration(seconds: 3),
      ));
    }
  }

  static String _fmtHdBytes(int b) {
    if (b >= 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    if (b >= 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    return '$b B';
  }

  static String _fmtHdSpeed(double bps) {
    if (bps <= 0) return '--';
    if (bps >= 1024 * 1024) {
      return '${(bps / 1024 / 1024).toStringAsFixed(1)} MB/s';
    }
    return '${(bps / 1024).toStringAsFixed(0)} KB/s';
  }

  static String _fmtHdEta(Duration? d) {
    if (d == null) return '--';
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return m > 0 ? '约 $m 分 $s 秒' : '约 $s 秒';
  }

  /// 朗读语速（§30.5 单源）：三档写进 ProgressService，[TtsService] 每次发声
  /// 现读现用——这里只改档位，不直接碰引擎参数，避免出现第二个参数源。
  Widget _speedCard(BuildContext context) {
    final progress = Provider.of<ProgressService>(context);
    final cur = progress.ttsSpeed;
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.speed, color: kPrimary, size: 20),
            const SizedBox(width: 8),
            Text('朗读语速', style: TextStyle(color: kText, fontSize: 14)),
          ]),
          const SizedBox(height: 4),
          Text('影响示范音、词块与讲解；磨耳朵文章按自己的倍速播放，不叠加这里',
              style: TextStyle(color: kTextMuted, fontSize: 12, height: 1.4)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final s in TtsSpeed.values)
                ChoiceChip(
                  label: Text(s.label,
                      style: TextStyle(
                          color: cur == s ? kText : kTextSecondary,
                          fontSize: 13)),
                  selected: cur == s,
                  selectedColor: kPrimary.withValues(alpha: 0.28),
                  backgroundColor: kBorderSoft,
                  side: BorderSide(
                      color: cur == s ? kPrimary : kBorderStrong),
                  onSelected: (_) => _setSpeed(progress, s),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            cur.hint,
            style: TextStyle(color: kTextFaint, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Future<void> _setSpeed(ProgressService progress, TtsSpeed s) async {
    if (progress.ttsSpeed == s) return;
    await progress.setTtsSpeed(s);
    // 只记档位，不含文本内容。
    progress.logEvent('voice_speed', {'speed': s.name});
    if (!mounted) return;
    setState(() {});
  }

  /// 阶段4 G2：用户英语水平。四级来自 G1 单源；只写偏好 kv，
  /// 不改内容原始等级、不写关卡进度、不自动解锁任何内容。
  Widget _userLevelCard(BuildContext context) {
    final progress = Provider.of<ProgressService>(context);
    final cur = progress.userCefr;
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(Icons.flag, color: kPrimary, size: 20),
            const SizedBox(width: 8),
            Text('我的英语水平', style: TextStyle(color: kText, fontSize: 14)),
          ]),
          const SizedBox(height: 4),
          Text('只用于推荐和预选内容等级；不会改变内容等级、关卡进度或已学记录',
              style: TextStyle(color: kTextMuted, fontSize: 12, height: 1.4)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final lv in productLevels)
                ChoiceChip(
                  label: Text(productLabel(lv),
                      style: TextStyle(
                          color: cur == lv ? kText : kTextSecondary,
                          fontSize: 13)),
                  selected: cur == lv,
                  selectedColor: kPrimary.withValues(alpha: 0.28),
                  backgroundColor: kBorderSoft,
                  side: BorderSide(color: cur == lv ? kPrimary : kBorderStrong),
                  onSelected: (_) => _setUserLevel(progress, lv),
                ),
              ChoiceChip(
                label: Text('未选择',
                    style: TextStyle(
                        color: cur == null ? kText : kTextSecondary,
                        fontSize: 13)),
                selected: cur == null,
                selectedColor: kPrimary.withValues(alpha: 0.28),
                backgroundColor: kBorderSoft,
                side:
                    BorderSide(color: cur == null ? kPrimary : kBorderStrong),
                onSelected: (_) => _setUserLevel(progress, null),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _setUserLevel(ProgressService progress, ProductLevel? level) async {
    if (progress.userCefr == level) return;
    await progress.setUserCefr(level);
    progress.logEvent('user_cefr_selected', {
      'level': level == null ? '' : productLevelKey(level),
      'source': 'settings',
    });
    if (!mounted) return;
    setState(() {});
  }

  /// 系统音色卡：S1-B 起不再渲染，保留代码供 S1-H 诊断区迁移。
  // ignore: unused_element
  Widget _voiceCard(BuildContext context) {
    final tts = Provider.of<TtsService>(context, listen: false);
    final sel = tts.selectedVoice;
    final isAuto = tts.preferredVoiceKey == null;
    final subtitle =
        sel == null ? '系统默认声音（点此选择）' : '${isAuto ? "自动优选 · " : ""}${sel.label}';
    final hdNote = tts.hdActive ? '当前优先高清发音，此处为系统备用音色' : null;
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.graphic_eq, color: kPrimary, size: 20),
          title:
              Text('发音音色', style: TextStyle(color: kText, fontSize: 14)),
          subtitle: Text(hdNote == null ? subtitle : '$subtitle\n$hdNote',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: _openVoicePicker,
        ),
      ),
    );
  }

  /// 音色分布埋点（指令 H）：只记配置维度，不含任何文本内容。
  void _logVoiceChoice(ProgressService progress, TtsService tts, bool auto) {
    final v = tts.selectedVoice;
    progress.logEvent('voice_selected', {
      'auto': auto,
      'locale': v?.locale ?? '',
      'accent': v?.accentLabel ?? '',
      'quality': v?.quality ?? '',
      'net': v?.networkRequired ?? false,
      'hd': tts.hdActive,
    });
  }

  Future<void> _openVoicePicker() async {
    final tts = Provider.of<TtsService>(context, listen: false);
    final progress = Provider.of<ProgressService>(context, listen: false);
    final voices = await tts.listVoices();
    if (!mounted) return;
    if (voices.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('当前语音引擎未提供可选音色，继续使用系统默认声音'),
        duration: Duration(seconds: 2),
      ));
      return;
    }
    final picked = await showAppSheet<_VoiceChoice>(
      context: context,
      backgroundColor: kBg,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetCtx).size.height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('发音音色',
                        style: TextStyle(
                            color: kText,
                            fontSize: 16,
                            fontWeight: FontWeight.w600)),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('点右侧喇叭试听并选用；默认自动优选质量最高的英文声音',
                        style: TextStyle(color: kTextMuted, fontSize: 12)),
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      ListTile(
                        leading:
                            Icon(Icons.auto_awesome, color: kPrimary),
                        title: Text('自动优选（推荐）',
                            style: TextStyle(color: kText)),
                        subtitle: Text(
                          tts.autoVoice == null
                              ? '按质量与引擎优先级自动选择'
                              : '当前：${tts.autoVoice!.label}',
                          style: TextStyle(
                              color: kTextMuted, fontSize: 12),
                        ),
                        trailing: tts.preferredVoiceKey == null
                            ? Icon(Icons.check, color: kPrimary)
                            : null,
                        onTap: () =>
                            Navigator.pop(sheetCtx, const _VoiceChoice(null)),
                      ),
                      Divider(color: kBorder, height: 1),
                      for (final v in voices)
                        ListTile(
                          title: Text(
                            '${v.locale} · ${v.name.split("#").last}',
                            style: TextStyle(color: kText, fontSize: 14),
                          ),
                          subtitle: Text(v.label,
                              style: TextStyle(
                                  color: kTextMuted, fontSize: 12)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: Icon(Icons.volume_up,
                                    color: kPrimary, size: 20),
                                tooltip: '试听',
                                onPressed: () async {
                                  final ok = await tts.auditionVoice(v);
                                  if (!ok) {
                                    if (sheetCtx.mounted) {
                                      ScaffoldMessenger.of(sheetCtx)
                                          .showSnackBar(const SnackBar(
                                        content: Text('该音色暂不可用'),
                                        duration: Duration(seconds: 2),
                                      ));
                                    }
                                    return;
                                  }
                                  await progress.setTtsVoiceKey(v.key);
                                  _logVoiceChoice(progress, tts, false);
                                  if (!sheetCtx.mounted || !mounted) return;
                                  setSheetState(() {});
                                  setState(() => _ttsStatus = tts.status);
                                },
                              ),
                              if (tts.preferredVoiceKey == v.key)
                                Icon(Icons.check, color: kPrimary)
                              else
                                const SizedBox(width: 24),
                            ],
                          ),
                          onTap: () => Navigator.pop(sheetCtx, _VoiceChoice(v)),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    final ok = await tts.selectVoice(picked.voice);
    await progress.setTtsVoiceKey(ok ? picked.voice?.key : null);
    _logVoiceChoice(progress, tts, picked.voice == null);
    if (!mounted) return;
    setState(() => _ttsStatus = tts.status);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? (picked.voice == null
              ? '已恢复自动优选：${tts.selectedVoice?.label ?? "系统默认"}'
              : '已切换发音音色：${tts.selectedVoice?.label ?? picked.voice!.label}')
          : '该音色暂不可用，已回落到系统默认声音'),
      duration: const Duration(seconds: 2),
    ));
  }

  /// 浸泡层预览入口（仅 Debug）：首页常驻入口在 Q-3/Q-4 接入。
  Widget _listeningDebugEntry(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kPrimary.withValues(alpha: 0.35)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.headphones, color: kPrimary),
          title: Text('磨耳朵（预览）', style: TextStyle(color: kText)),
          subtitle: Text('浸泡层播放器 · 1.5.4 预览',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.chevron_right, color: kTextFaint),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const ListeningDebugScreen()),
          ),
        ),
      ),
    );
  }

  /// 留存通知卡片：开关 + 提醒时间选择。
  Widget _notificationCard(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          children: [
            SwitchListTile(
              title: Text('每日练习提醒', style: TextStyle(color: kText)),
              subtitle: Text('每天固定时间提醒开口练习（本地通知）',
                  style: TextStyle(color: kTextMuted, fontSize: 12)),
              value: _notifOn,
              activeThumbColor: kPrimary,
              onChanged: _toggleNotif,
            ),
            if (_notifOn)
              ListTile(
                leading: Icon(Icons.schedule, color: kPrimary),
                title: Text('提醒时间', style: TextStyle(color: kText)),
                trailing: Text(
                  '${_notifHour.toString().padLeft(2, '0')}:${_notifMinute.toString().padLeft(2, '0')}',
                  style: TextStyle(
                      color: kPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w600),
                ),
                onTap: _pickNotifTime,
              ),
            Divider(height: 1, color: kBorder),
            SwitchListTile(
              title: Text('到期复习提醒', style: TextStyle(color: kText)),
              subtitle: Text('有词块到复习时间时提醒一次（本地通知）',
                  style: TextStyle(color: kTextMuted, fontSize: 12)),
              value: _reviewNotifOn,
              activeThumbColor: kPrimary,
              onChanged: _toggleReviewNotif,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleSound(bool v) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    await p.setSoundOn(v);
    if (mounted) setState(() => _soundOn = v);
  }

  /// B7：音效开关（震动跟随系统，不提供独立开关）。
  Widget _soundCard(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SwitchListTile(
          title: Text('音效', style: TextStyle(color: kText)),
          subtitle: Text('答对提示音（关闭后仅保留视觉反馈）',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          value: _soundOn,
          activeThumbColor: kPrimary,
          onChanged: _toggleSound,
        ),
      ),
    );
  }

  /// 词块联动：磨耳朵播单阈值（1.10.0）。
  ///
  /// 只存一个数（kv `clip.linkage.threshold`），不另记「是否已联动」——
  /// 达标与否每次由已收录句子数现算，删包、改阈值都不会留下脏状态。
  Widget _clipLinkageCard(BuildContext context) {
    final off = _clipThreshold == 0;
    return Container(
      key: const ValueKey('settings_clip_threshold'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('磨耳朵联动阈值', style: TextStyle(color: kText, fontSize: 15)),
          const SizedBox(height: 4),
          Text(
            '收进「我的英语本」的英文句子会自动抽成词块；累计到阈值后，'
            '磨耳朵里出现词块播单。现在已收录 $_clipSentences 句可学句子。',
            style: TextStyle(color: kTextMuted, fontSize: 12, height: 1.45),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final v in kClipThresholdOptions)
                ChoiceChip(
                  key: ValueKey('settings_clip_chip_$v'),
                  label: Text(v == 0 ? '关闭' : '$v 句'),
                  selected: _clipThreshold == v,
                  onSelected: (_) => _setClipThreshold(v),
                  selectedColor: kPrimary,
                  backgroundColor: kCardAlt,
                  labelStyle: TextStyle(
                    color: _clipThreshold == v ? kOnPrimary : kTextSecondary,
                    fontSize: 13,
                  ),
                  side: BorderSide(color: kBorderSoft),
                ),
            ],
          ),
          if (off) ...[
            const SizedBox(height: 8),
            Text('关闭只是不再往磨耳朵推词块播单；词块库、收录的句子和学习记录都还在。',
                style: TextStyle(color: kTextFaint, fontSize: 11)),
          ],
        ],
      ),
    );
  }

  Future<void> _setClipThreshold(int value) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    final saved = await saveClipThreshold(p.database, value);
    if (mounted) setState(() => _clipThreshold = saved);
  }

  /// 外观与主题（1.7.0）：卡片本体在 ui/theme_card.dart，可单独测试。
  Widget _themeCard(BuildContext context) => const ThemeCard();

  Future<void> _toggleAiNet(bool v) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    await p.setAiNetOn(v);
    if (mounted) setState(() => _aiNetOn = v);
  }

  /// 隐私开关：关闭后「自由造句」不再向云端发送识别文本，改由本机规则引擎判定。
  Widget _aiNetCard(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SwitchListTile(
          title: Text('AI 联网点评', style: TextStyle(color: kText)),
          subtitle: Text(
            _aiNetOn
                ? '开启：自由造句会把句子文本发送到你配置的 AI 服务商生成点评（不含录音与设备信息）'
                : '已关闭：自由造句仅用本机规则判定，不发送任何数据',
            style: TextStyle(color: kTextMuted, fontSize: 12),
          ),
          value: _aiNetOn,
          activeThumbColor: kPrimary,
          onChanged: _toggleAiNet,
        ),
      ),
    );
  }

  /// A7：反馈入口（发邮件 / 复制邮箱）。
  Widget _feedbackEntry(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.feedback_outlined, color: kPrimary),
          title: Text('反馈与建议', style: TextStyle(color: kText)),
          subtitle: Text('发邮件或复制邮箱',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: () => showFeedbackSheet(context),
        ),
      ),
    );
  }

  /// ASR-203 自检入口：设置 → 诊断。
  Widget _diagnosticsEntry(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          key: const Key('diagnostics-entry'),
          leading: Icon(Icons.bug_report_outlined, color: kPrimary),
          title: Text('诊断与自检', style: TextStyle(color: kText)),
          subtitle: Text(
              '进度完整性（台账/断点/环/分数）、语音与音频资源、更新链路，'
              '异常可一键修复并留档',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const DiagnosticsScreen()),
          ),
        ),
      ),
    );
  }

  /// GPLv3 合规入口：全文许可证 + 书面源码要约随 APK 分发并可见。
  Widget _legalEntry(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(Icons.gavel, color: kPrimary),
          title: Text('开源许可与源码', style: TextStyle(color: kText)),
          subtitle: Text('eSpeak NG（GPLv3）全文与对应源码获取方式',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
          trailing: Icon(Icons.arrow_forward_ios,
              size: 16, color: kTextFaint),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const LegalScreen()),
          ),
        ),
      ),
    );
  }

  Widget _label(String t) =>
      Text(t, style: TextStyle(color: kTextSecondary, fontSize: 14));

  InputDecoration _dec(String hint) => InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: kTextFaint),
        filled: true,
        fillColor: kCard,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
      );

  /// ASR-215 P2-2：Azure 密钥/区域从设置首屏收进「高级」。
  /// 实测依据（1.8.3 新用户走查 E5_settings.png）：新人一进设置就撞见两个
  /// 「粘贴密钥」输入框，99% 用不到，还会误以为不填就不能用——本产品默认全离线，
  /// 这组字段只是「本机没听清时改用微软云端兜底」的可选开关。
  Widget _advancedCloudCard() => ExpansionTile(
        tilePadding: EdgeInsets.zero,
        shape: const Border(),
        title: Text('高级（可选）：云端识别密钥',
            style: TextStyle(color: kText, fontSize: 15)),
        subtitle: Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text('默认不用填。只有你想让本机没听清的那句走微软云端再听一遍时才用。',
              style: TextStyle(color: kTextMuted, fontSize: 12)),
        ),
        children: [
          Align(alignment: Alignment.centerLeft, child: _label('Azure 语音密钥')),
          const SizedBox(height: 8),
          TextField(
            controller: _key,
            obscureText: true,
            style: TextStyle(color: kText),
            decoration: _dec('粘贴密钥（可选）'),
          ),
          const SizedBox(height: 12),
          Align(alignment: Alignment.centerLeft, child: _label('Azure 区域')),
          const SizedBox(height: 8),
          TextField(
            controller: _region,
            style: TextStyle(color: kText),
            decoration: _dec('例如 eastasia（可选）'),
          ),
          const SizedBox(height: 8),
        ],
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _advancedCloudCard(),
            const SizedBox(height: 16),
            _engineRow(),
            const SizedBox(height: 12),
            _asrEnhanceCard(),
            const SizedBox(height: 12),
            _ttsRow(context),
            const SizedBox(height: 12),
            // S1-B：两张旧声音卡合并为一个全局语义音色入口。
            GlobalVoiceCard(
              settings: context.watch<VoiceSettings>(),
              catalog: context.read<VoiceCatalog>(),
              service: context.read<UnifiedVoiceService>(),
              env: AppEnvConfig.env,
              // 只有 dev 测试音色能力开启时才接资源适配器（S4 在线音源）；
              // prod 与所有既有测试装配下为 null，界面与阶段2逐字一致。
              resources: _devVoiceResources(context),
              packResources: _voicePackResources(context),
            ),
            const SizedBox(height: 12),
            _speedCard(context),
            const SizedBox(height: 12),
            _userLevelCard(context),
            if (kDebugMode || AppEnvConfig.isDev || _kListeningPreview) ...[
              const SizedBox(height: 12),
              _listeningDebugEntry(context),
            ],
            const SizedBox(height: 16),
            _notificationCard(context),
            const SizedBox(height: 12),
            _soundCard(context),
            const SizedBox(height: 12),
            _themeCard(context),
            const SizedBox(height: 12),
            _clipLinkageCard(context),
            const SizedBox(height: 12),
            _diagnosticsEntry(context),
            const SizedBox(height: 12),
            _recordingCard(context),
            const SizedBox(height: 12),
            _backupEntry(context),
            const SizedBox(height: 12),
            _feedbackEntry(context),
            const SizedBox(height: 20),

            // —— AI 助手：常驻入口 ——
            _aiCoachEntry(context),
            const SizedBox(height: 12),
            _aiNetCard(context),
            const SizedBox(height: 14),
            _advancedCard(context),
            if (kDebugMode || _kVoiceBench) ...[
              const SizedBox(height: 12),
              _voiceBenchEntry(context),
            ],
            const SizedBox(height: 12),
            _legalEntry(context),
            const SizedBox(height: 20),

            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: kPrimary),
                onPressed: _save,
                child: Text('保存', style: TextStyle(color: kOnPrimary)),
              ),
            ),
            const SizedBox(height: 20),
            Divider(color: kBorder),
            _licenseCard(context),
            const SizedBox(height: 16),
            _label('应用更新'),
            const SizedBox(height: 6),
            Text('更新源已内置，无需配置。',
                style: TextStyle(color: kTextMuted, fontSize: 12)),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: _checkUpdate,
                child:
                    Text('检查更新', style: TextStyle(color: kTextSecondary)),
              ),
            ),
            const SizedBox(height: 24),
            Center(
              child: Text('ChunkSpoke v$_ver',
                  style: TextStyle(color: kTextFaint)),
            ),
          ],
        ),
      ),
    );
  }

  /// 「高级」折叠区：自定义模型开关 + 三输入框 + 测试连接 + 清除配置。
  Widget _advancedCard(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      // Material(transparency)：在背景 DecoratedBox 与 ExpansionTile 内部 ListTile
      // 之间提供 Material 锚点，消除「水波纹不可见」断言（对 debug/测试有效）。
      child: Material(
        type: MaterialType.transparency,
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            initiallyExpanded: _customOn,
            title:
                Text('高级', style: TextStyle(color: kText, fontSize: 15)),
            subtitle: Text('AI 模型（智谱 GLM / 自定义，默认关）',
                style: TextStyle(color: kTextMuted, fontSize: 12)),
            childrenPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('启用在线 AI 助手', style: TextStyle(color: kText)),
                subtitle: Text('开启后 AI 助手才会联网；关闭即只用本机规则引擎',
                    style: TextStyle(color: kTextMuted, fontSize: 12)),
                value: _customOn,
                activeThumbColor: kPrimary,
                onChanged: (v) => setState(() => _customOn = v),
              ),
              if (_customOn) ...[
                _label('服务商'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final pr in kLlmPresets)
                      ChoiceChip(
                        label: Text(pr.label),
                        selected: _presetId == pr.id,
                        onSelected: (_) => _applyPreset(pr),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                _label('接口地址'),
                const SizedBox(height: 6),
                TextField(
                  controller: _customUrl,
                  style: TextStyle(color: kText, fontSize: 13),
                  decoration: _dec(_presetId == glmPreset.id
                      ? glmPreset.urlHint
                      : customPreset.urlHint),
                ),
                const SizedBox(height: 10),
                _label('模型名'),
                const SizedBox(height: 6),
                TextField(
                  controller: _customModel,
                  style: TextStyle(color: kText, fontSize: 13),
                  decoration: _dec(_presetId == glmPreset.id
                      ? glmPreset.modelHint
                      : customPreset.modelHint),
                ),
                if (_presetId == glmPreset.id)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                        '默认 glm-4.7-flash 为免费档；名称含 flashX 的为付费档，请按需选择。\n'
                        '备选模型：glm-4-flash-250414（主模型不可用时手动切换）',
                        style: TextStyle(color: kTextFaint, fontSize: 11)),
                  ),
                const SizedBox(height: 10),
                _label('API Key'),
                const SizedBox(height: 6),
                TextField(
                  controller: _customKey,
                  obscureText: true,
                  style: TextStyle(color: kText, fontSize: 13),
                  decoration: _dec(_presetId == glmPreset.id
                      ? '粘贴智谱 API Key'
                      : '粘贴服务商的 API Key'),
                ),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _showGlmKeyGuide,
                    style: TextButton.styleFrom(
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    child: Text('三分钟填 GLM Key →',
                        style: TextStyle(color: kPrimary, fontSize: 12)),
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    ElevatedButton(
                      style:
                          ElevatedButton.styleFrom(backgroundColor: kPrimary),
                      onPressed: _testing ? null : _testConnection,
                      child: _testing
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: kOnPrimary),
                                ),
                                const SizedBox(width: 8),
                                Text('测试中…',
                                    style: TextStyle(color: kOnPrimary)),
                              ],
                            )
                          : Text(
                              _testOk == null
                                  ? '测试连接'
                                  : (_testOk == true ? '重新测试' : '重试连接'),
                              style: TextStyle(color: kOnPrimary)),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton(
                      onPressed: _clearCustom,
                      child: Text('清除配置',
                          style: TextStyle(color: kPrimary)),
                    ),
                  ],
                ),
                if (_testMsg != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(_testMsg!,
                        style: TextStyle(
                            color: _testOk == true ? kUnlocked : kError,
                            fontSize: 13)),
                  ),
                const SizedBox(height: 8),
                Text(
                  '会发送：你说的句子文本 + 学习统计摘要（不发送录音音频，不上传学习记录）。\n'
                  'Key 只存本机（Android Keystore 加密），不上传、不进日志、不进导出；失败不会自动改用别的服务商。',
                  style: TextStyle(color: kTextFaint, fontSize: 11, height: 1.5),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 语音分组：录音留存（排障）+ 分享最近一次录音。
  ///
  /// 分享入口**只在开关打开时出现**，且只取最近一次留存的那份录音——
  /// 不做历史列表、不做批量导出，避免把录音变成可翻查的资产。
  Widget _recordingCard(BuildContext context) {
    final on = RecordingService.keepLastWavForDebug;
    return Container(
      decoration: BoxDecoration(
        color: kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          children: [
            SwitchListTile(
              title: Text('保存最近一次录音（排障）',
                  style: TextStyle(color: kText)),
              subtitle: Text(
                  '默认关；开启后停止录音时复制到应用文档 asr_debug/last.wav',
                  style: TextStyle(color: kTextMuted, fontSize: 12)),
              value: on,
              activeThumbColor: kPrimary,
              onChanged: (v) =>
                  setState(() => RecordingService.keepLastWavForDebug = v),
            ),
            if (on) ...[
              Divider(color: kBorder, height: 1),
              ListTile(
                leading:
                    Icon(Icons.ios_share, color: kPrimary, size: 20),
                title: Text('分享最近一次录音',
                    style: TextStyle(color: kText)),
                subtitle: Text(
                    '只取最近一次录音 · 分享前请自行确认内容',
                    style: TextStyle(color: kTextMuted, fontSize: 12)),
                trailing: Icon(Icons.arrow_forward_ios,
                    size: 16, color: kTextFaint),
                onTap: _shareLastRecording,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _shareLastRecording() async {
    final ok = await RecordingService.shareLast();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok ? '已打开系统分享面板，分享前请自行确认' : '还没有可分享的录音，先说一句再来'),
      duration: const Duration(seconds: 2),
    ));
  }
}

/// 音色选择结果包装：null voice 表示「自动优选」，与取消弹窗区分。
class _VoiceChoice {
  final TtsVoice? voice;
  const _VoiceChoice(this.voice);
}
