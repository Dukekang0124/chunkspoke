/// S1-B 全局音色设置卡。
///
/// 只展示产品语义名称与 dev 指定音源名；供应商 Voice ID / 模型 ID 永不进入 UI。
/// pending 音色一律不可选，并显示明确原因，不伪造可用状态。
///
/// dev 指定音源（S4_V1 / S4_V3）：云端在线合成，明确标注「需要网络（非离线）」，
/// 每个音色独立试听；失败给出具体原因与重试入口，不静默降级到系统 TTS/Piper。
library;

import 'package:flutter/material.dart';

import '../services/app_env.dart';
import '../services/voice/dev_voice_test.dart';
import '../services/voice/unified_voice_service.dart';
import '../services/voice/voice_catalog.dart';
import '../services/voice/voice_descriptor.dart';
import '../services/voice/voice_pack_resources.dart';
import '../services/voice/voice_settings.dart';
import 'theme.dart';

/// 语义音色的不可用原因。纯函数，便于 UI 测试直接断言。
String voiceUnavailableReason(VoiceDescriptor voice) {
  if (!voice.license.isConfirmed) return '授权未确认，暂不可用';
  if (voice.status != 'active') return '音色尚未启用';
  return '音色资源尚未就绪';
}

/// 是否允许 UI 选择该语义音色。
bool voiceSelectable(VoiceDescriptor voice) =>
    voice.isProductionEligible;

/// dev 测试音色的资源状态文案（只描述真实下载/校验状态，不伪造授权）。
String devVoiceStatusText(VoiceReadiness readiness) {
  return switch (readiness) {
    VoiceReadiness.ready => '资源已就绪 · 可离线播放',
    VoiceReadiness.needsDownload => '资源未下载',
    VoiceReadiness.failed => '资源校验失败，请重新下载',
    VoiceReadiness.unsupported => '当前音色没有可用引擎绑定',
  };
}

class GlobalVoiceCard extends StatefulWidget {
  const GlobalVoiceCard({
    super.key,
    required this.settings,
    required this.catalog,
    required this.service,
    required this.env,
    this.resources,
    this.packResources,
  });

  final VoiceSettings settings;
  final VoiceCatalog catalog;
  final UnifiedVoiceService service;
  final AppEnv env;

  /// dev 开发测试音色资源适配器；prod / 未开启能力时为 null，
  /// 此时整张卡与阶段2完全一致（不渲染任何试听 UI）。
  final DevVoiceResources? resources;

  /// 正式离线音色（已确认授权的 piper_vits）发音包资源适配器：
  /// 下载 / 进度 / 就绪 / 重试。与 [resources] 互不替代，按音色绑定分流。
  final VoicePackResources? packResources;

  @override
  State<GlobalVoiceCard> createState() => _GlobalVoiceCardState();
}

class _GlobalVoiceCardState extends State<GlobalVoiceCard> {
  @override
  void initState() {
    super.initState();
    widget.settings.addListener(_onVoiceChanged);
  }

  @override
  void dispose() {
    widget.settings.removeListener(_onVoiceChanged);
    super.dispose();
  }

  void _onVoiceChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _select(VoiceDescriptor voice) async {
    // 用户主动切换必须在配置层再做一次资格校验：UI 的 onTap 禁用只是第一道，
    // 不能让 pending 音色通过绕过 UI 的路径写进 activeVoiceId。
    final ok = await widget.service.selectVoice(voice.id, requireEligible: true);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(voiceUnavailableReason(voice))),
      );
      return;
    }
    // 切一次即全产品生效：把现有承载的生效音色同步到新语义位。
    if (ok) {
      await widget.resources?.activate(voice.id);
      await widget.packResources?.activate(voice.id);
    }
  }

  Future<void> _audition(VoiceDescriptor voice) async {
    final resources = widget.resources;
    final s4 = devS4VoiceFor(voice.id);
    if (s4 != null && resources != null) {
      // S4 每个音色独立试听：只播被点的那一个，不改变全局选择。
      final err = await resources.audition(voice.id);
      if (!mounted) return;
      if (err != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(err),
          action: SnackBarAction(
            key: Key('voice_retry_action_${voice.id}'),
            label: '重试',
            onPressed: () => _audition(voice),
          ),
        ));
      }
      setState(() {});
      return;
    }
    final r = await widget.service.speak(
      "I'd like a cup of coffee.",
      purpose: VoicePurpose.audition,
    );
    if (!r.ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(r.message ?? '当前音色无法播放')),
      );
    }
  }

  Future<void> _download(VoiceDescriptor voice, {bool retry = false}) async {
    // dev 指定音源（S4 在线）走 DevVoiceResources；正式离线音色走发音包适配器。
    final dev = widget.resources;
    if (dev != null && devS4VoiceFor(voice.id) != null) {
      await dev.download(voice.id, retry: retry);
    } else {
      await widget.packResources?.download(voice.id, retry: retry);
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final active = settings.activeVoice;
    final options = widget.env == AppEnv.prod
        ? widget.catalog.selectableFor(env: widget.env)
        : widget.catalog.voices;
    final resources = widget.resources;
    final pack = widget.packResources;
    final devMode = resources != null;
    final activeS4 = devS4VoiceFor(settings.activeVoiceId);
    final currentLabel = active?.label ?? settings.activeVoiceId;
    final statusLine = devMode
        ? (activeS4 != null
            ? '${activeS4.displayName} · ${activeS4.networkNote}'
            : '当前：$currentLabel · ${devVoiceStatusText(widget.service.readiness)}')
        : (settings.activeIsProductionEligible
            ? '当前：$currentLabel · ${switch (widget.service.readiness) {
                VoiceReadiness.ready => '可用 · 离线已就绪',
                VoiceReadiness.failed => '音色资源校验失败，请重新下载',
                VoiceReadiness.needsDownload => '音色资源未下载，下载即可离线使用',
                VoiceReadiness.unsupported => '当前音色没有可用引擎绑定',
              }}'
            : '当前：$currentLabel · ${voiceUnavailableReason(active ?? const VoiceDescriptor(id: "none", label: "未配置", gender: "unspecified", license: VoiceLicense(status: VoiceLicenseStatus.pending), bindings: <String, VoiceBinding>{}, status: "experimental"))}');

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
          Row(
            children: [
              Icon(Icons.record_voice_over_rounded, color: kPrimary, size: 20),
              const SizedBox(width: 8),
              Text('全局音色',
                  style: TextStyle(color: kText, fontSize: 14)),
              if (devMode && activeS4 != null) ...[
                const SizedBox(width: 8),
                Text('指定音源',
                    style: TextStyle(color: kPrimary, fontSize: 11)),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Text(
            statusLine,
            style: TextStyle(color: kTextMuted, fontSize: 12, height: 1.4),
          ),
          if (devMode && activeS4 != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                'S4 指定音源为云端音色：朗读/磨耳朵/单词句子均需联网合成，不提供离线包',
                style: TextStyle(color: kTextFaint, fontSize: 11, height: 1.4),
              ),
            ),
          const SizedBox(height: 8),
          if (options.isEmpty)
            Text(
              '正式音色准备中，当前没有可选音色。学习流程仍可正常使用。',
              style: TextStyle(color: kTextFaint, fontSize: 12, height: 1.4),
            )
          else
            ...options.map((voice) {
              final selected = voice.id == settings.activeVoiceId;
              // 默认与 voiceSelectable（isProductionEligible）等价；
              // dev 测试能力开启时由配置层把白名单音色判为可选，prod 不变。
              final enabled = settings.canUserSelect(voice.id);
              final s4 = devS4VoiceFor(voice.id);
              final s4Dev = devMode && s4 != null;
              // 正式离线音色（已确认授权的 piper_vits 绑定）：按发音包真实状态渲染。
              final packBacked = enabled &&
                  pack != null &&
                  voice.bindingFor.piperVits?.isConfirmed == true;
              final packDownloading = packBacked && pack.downloading(voice.id);
              final packProgress = packBacked ? pack.progress(voice.id) : null;
              final packErr = packBacked ? pack.error(voice.id) : null;
              final packReady = packBacked && pack.ready(voice.id);
              final downloading = devMode && resources.downloading(voice.id);
              final err = devMode ? resources.error(voice.id) : null;
              final ready = devMode && resources.ready(voice.id);
              final progress = devMode ? resources.progress(voice.id) : null;
              final title = s4Dev ? s4.displayName : voice.label;
              final subtitle = s4Dev
                  ? (downloading
                      ? '正在合成试听…'
                      : err != null
                          ? '播放失败：$err'
                          : selected
                              ? '当前使用 · ${s4.networkNote}'
                              : '${s4.networkNote} · 点击切换')
                  : packBacked
                      ? (packDownloading
                          ? '资源下载中${packProgress == null ? '' : ' ${(packProgress * 100).toStringAsFixed(0)}%'}'
                          : packErr != null
                              ? '资源下载/校验失败：$packErr'
                              : packReady
                                  ? (selected ? '当前使用 · 已就绪，可离线播放' : '已就绪 · 点击切换')
                                  : '资源未下载，点右侧按钮下载')
                      : devMode
                          ? (downloading
                              ? '资源下载中${progress == null ? '' : ' ${(progress * 100).toStringAsFixed(0)}%'}'
                              : err != null
                                  ? '资源下载/校验失败：$err'
                                  : ready
                                      ? (selected ? '当前使用 · 已就绪，可离线播放' : '已就绪 · 点击切换')
                                      : '资源未下载，点右侧按钮下载')
                          : (enabled
                              ? (selected ? '当前使用' : '点击切换')
                              : voiceUnavailableReason(voice));
              return Material(
                type: MaterialType.transparency,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    voice.gender == 'female'
                        ? Icons.female
                        : voice.gender == 'male'
                            ? Icons.male
                            : Icons.volume_up_outlined,
                    color: enabled ? kPrimary : kTextFaint,
                    size: 18,
                  ),
                  title: Text(title,
                      style: TextStyle(
                          color: enabled ? kText : kTextSecondary,
                          fontSize: 14)),
                  subtitle: Text(
                    subtitle,
                    style: TextStyle(
                        color: (err != null && s4Dev) || packErr != null
                            ? kError
                            : kTextFaint,
                        fontSize: 11),
                  ),
                  trailing: s4Dev
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (selected)
                              Icon(Icons.check_circle, color: kPrimary, size: 18),
                            if (!downloading)
                              IconButton(
                                key: Key('voice_audition_${voice.id}'),
                                icon: const Icon(Icons.play_arrow, size: 20),
                                tooltip: '试听 ${s4.displayName}',
                                onPressed: () => _audition(voice),
                              ),
                            if (err != null && !downloading)
                              IconButton(
                                key: Key('voice_retry_${voice.id}'),
                                icon: const Icon(Icons.refresh, size: 18),
                                tooltip: '重试试听 ${s4.displayName}',
                                onPressed: () => _audition(voice),
                              ),
                          ],
                        )
                      : packBacked
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (selected)
                                  Icon(Icons.check_circle,
                                      color: kPrimary, size: 18),
                                if (packDownloading)
                                  const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2)),
                                if (!packDownloading && !packReady)
                                  IconButton(
                                    key: Key('voice_download_${voice.id}'),
                                    icon: Icon(
                                        packErr != null
                                            ? Icons.refresh
                                            : Icons.download,
                                        size: 18),
                                    tooltip: packErr != null
                                        ? '重新下载离线音色资源'
                                        : '下载离线音色资源',
                                    onPressed: () =>
                                        _download(voice, retry: packErr != null),
                                  ),
                                if (!packDownloading && packReady)
                                  IconButton(
                                    key: Key('voice_audition_${voice.id}'),
                                    icon: const Icon(Icons.play_arrow, size: 18),
                                    tooltip: '试听 ${voice.label}',
                                    onPressed: () => _audition(voice),
                                  ),
                              ],
                            )
                          : devMode
                              ? Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (selected)
                                      Icon(Icons.check_circle,
                                          color: kPrimary, size: 18),
                                    if (downloading)
                                      const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2)),
                                    if (!downloading && !ready)
                                      IconButton(
                                        key: Key('voice_download_${voice.id}'),
                                        icon: Icon(
                                            err != null
                                                ? Icons.refresh
                                                : Icons.download,
                                            size: 18),
                                        tooltip: err != null ? '重新下载' : '下载音色资源',
                                        onPressed: () =>
                                            _download(voice, retry: err != null),
                                      ),
                                    if (!downloading && ready)
                                      IconButton(
                                        key: Key('voice_audition_${voice.id}'),
                                        icon: const Icon(Icons.play_arrow, size: 18),
                                        tooltip: '试听当前音色',
                                        onPressed: () => _audition(voice),
                                      ),
                                  ],
                                )
                              : (selected
                                  ? Icon(Icons.check_circle,
                                      color: kPrimary, size: 18)
                                  : null),
                  onTap: enabled ? () => _select(voice) : null,
                ),
              );
            }),
        ],
      ),
    );
  }
}
