/// S1-B 全局音色设置卡。
///
/// 只展示产品语义名称；供应商 Voice ID / 模型 ID 永不进入 UI。
/// pending 音色一律不可选，并显示明确原因，不伪造可用状态。
library;

import 'package:flutter/material.dart';

import '../services/app_env.dart';
import '../services/voice/unified_voice_service.dart';
import '../services/voice/voice_catalog.dart';
import '../services/voice/voice_descriptor.dart';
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

class GlobalVoiceCard extends StatefulWidget {
  const GlobalVoiceCard({
    super.key,
    required this.settings,
    required this.catalog,
    required this.service,
    required this.env,
  });

  final VoiceSettings settings;
  final VoiceCatalog catalog;
  final UnifiedVoiceService service;
  final AppEnv env;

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

  Future<void> _select(String id) async {
    final ok = await widget.service.selectVoice(id);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该音色当前不可选')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final active = settings.activeVoice;
    final options = widget.env == AppEnv.prod
        ? widget.catalog.selectableFor(env: widget.env)
        : widget.catalog.voices;
    final currentLabel = active?.label ?? settings.activeVoiceId;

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
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '当前：$currentLabel · ${settings.activeIsProductionEligible ? "可用" : voiceUnavailableReason(active ?? const VoiceDescriptor(id: "none", label: "未配置", gender: "unspecified", license: VoiceLicense(status: VoiceLicenseStatus.pending), bindings: <String, VoiceBinding>{}, status: "experimental"))}',
            style: TextStyle(color: kTextMuted, fontSize: 12, height: 1.4),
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
              final enabled = voiceSelectable(voice);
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
                  title: Text(voice.label,
                      style: TextStyle(
                          color: enabled ? kText : kTextSecondary,
                          fontSize: 14)),
                  subtitle: Text(
                    enabled
                        ? (selected ? '当前使用' : '点击切换')
                        : voiceUnavailableReason(voice),
                    style: TextStyle(color: kTextFaint, fontSize: 11),
                  ),
                  trailing: selected
                      ? Icon(Icons.check_circle, color: kPrimary, size: 18)
                      : null,
                  onTap: enabled ? () => _select(voice.id) : null,
                ),
              );
            }),
        ],
      ),
    );
  }
}
