import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/content_pack.dart';
import '../services/learning_flow.dart';
import '../services/voice/voice_descriptor.dart';
import '../services/voice/unified_voice_service.dart';
import '../services/voice_speed.dart';
import '../ui/theme.dart';
import '../ui/motion.dart';
import '../ui/feedback.dart';

class ListenPickResult {
  final int hits;
  final int rounds;
  final int attempts;

  const ListenPickResult({
    required this.hits,
    required this.rounds,
    required this.attempts,
  });

  bool get star => listenStar(hits, rounds) == 1;
}

/// ② 听辨：同一词块按 2~3 档语速播放（复习 2 轮、新学 3 轮），
/// 每轮从 3 个词块选项中选出听到的那一块。首猜命中计 1 轮；
/// 点错不判死，给一次重听机会，连续错两次才标出答案。
class ListenPickStep extends StatefulWidget {
  final Chunk chunk;
  final Level level;
  final int rounds;
  final void Function(ListenPickResult result) onDone;

  const ListenPickStep({
    required this.chunk,
    required this.level,
    required this.onDone,
    this.rounds = 3,
    super.key,
  });

  @override
  State<ListenPickStep> createState() => _ListenPickStepState();
}

class _ListenPickStepState extends State<ListenPickStep> {
  late final List<double> _rates;

  /// 用户语速档位倍率：三档绝对语速与「慢/常/快」标签阈值同源缩放。
  late final double _scale;
  late List<String> _options;
  int _round = 0;
  int _hits = 0;
  int _attempts = 0;
  int _wrongThisRound = 0;
  bool _roundPassed = false;
  bool _revealed = false;
  bool _roundMissed = false;
  String? _wrongText;
  double _shake = 0;

  /// 朗读不可用：改为「看文本自评」的明确兜底，不再反复弹修复框。
  bool _ttsMissing = false;

  /// 统一语音入口（全局音色与语速唯一来源）；测试未装配时为 null → 文本兜底。
  UnifiedVoiceService? get _voice {
    try {
      return Provider.of<UnifiedVoiceService>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  double get _rate => _rates[_round.clamp(0, _rates.length - 1)];

  String get _speedLabel {
    if (_rate <= listenRateCut(kListenSlowRate, _scale) + 0.001) return '慢速';
    if (_rate >= listenRateCut(kListenFastRate, _scale) - 0.001) return '快速';
    return '常速';
  }

  @override
  void initState() {
    super.initState();
    _scale = _voice?.globalRateFactor ?? 1.0;
    _rates = listenRates(reviewMode: widget.rounds <= 2, scale: _scale);
    _buildOptions();
    _ttsMissing = !(_voice?.canSpeak ?? false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_ttsMissing) _play();
    });
  }

  void _buildOptions() {
    final target = widget.chunk.text;
    final content = Provider.of<ContentPack>(context, listen: false);
    final others = <String>{
      for (final lv in content.levels)
        for (final c in lv.chunks)
          if (c.text != target) c.text,
      ...widget.level.chunks.where((c) => c.text != target).map((c) => c.text),
    }.toList()
      ..shuffle();
    _options = [target, ...others.take(2)]..shuffle();
  }

  /// 慢/常/快速三档经统一语音入口下发（purpose=listeningPick + 显式倍率），
  /// 不再直调旧 TTS；不可用时退回看文本自评（不阻断听辨）。
  Future<void> _play() async {
    if (_ttsMissing) return;
    final voice = _voice;
    if (voice == null) {
      if (mounted) setState(() => _ttsMissing = true);
      return;
    }
    // 三档是相对 0.22 基准的系统绝对语速 → 还原为统一倍率语义。
    final factor = (_rate / VoiceSpeed.systemBase).clamp(0.5, 2.0);
    final r = await voice.speak(
      widget.chunk.text,
      purpose: VoicePurpose.listeningPick,
      rate: factor,
    );
    if (!r.ok && mounted) {
      // 一次失败即切到持久兜底卡：给出替代方案，避免每轮重复弹框。
      setState(() => _ttsMissing = true);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(r.message ?? '当前音色无法播放'),
        duration: const Duration(seconds: 3),
      ));
    }
  }

  /// 用户手动复检朗读能力：恢复后回到正常听辨，否则保持文本兜底。
  ///
  /// 只通过统一入口判可播（不再绕过全局设置直读系统 TTS 引擎状态）。
  Future<void> _retryTts() async {
    final can = _voice?.canSpeak ?? false;
    if (can) {
      if (mounted) setState(() => _ttsMissing = false);
      await _play();
      return;
    }
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
      content: Text('仍然无法朗读，可先看文本完成听辨'),
      duration: Duration(seconds: 2),
    ));
  }

  void _finishWithoutAudio() {
    widget.onDone(ListenPickResult(
      hits: 0,
      rounds: _rates.length,
      attempts: _rates.length,
    ));
  }

  void _pick(String s) {
    if (_roundPassed) return;
    if (s == widget.chunk.text) {
      chimeCorrect();
      if (_wrongThisRound == 0) _hits++;
      setState(() => _roundPassed = true);
      return;
    }
    if (_revealed) return;
    buzzWrong(context);
    _attempts++;
    _wrongThisRound++;
    setState(() {
      _wrongText = s;
      _shake = 10;
      if (_wrongThisRound >= 2) {
        _revealed = true;
        _roundMissed = true;
      }
    });
    Future.delayed(const Duration(milliseconds: 150), () {
      if (mounted) setState(() => _shake = 0);
    });
  }

  void _nextRound() {
    if (_round < _rates.length - 1) {
      setState(() {
        _round++;
        _roundPassed = false;
        _revealed = false;
        _roundMissed = false;
        _wrongThisRound = 0;
        _wrongText = null;
        _buildOptions();
      });
      _play();
      return;
    }
    widget.onDone(ListenPickResult(
      hits: _hits,
      rounds: _rates.length,
      attempts: _attempts + _rates.length,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (_ttsMissing) return _ttsFallbackView();
    final total = _rates.length;
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Row(
            children: [
              Text('听辨 · 第 ${_round + 1}/$total 轮',
                  style: TextStyle(
                      color: kPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600)),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: kPrimary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: kPrimary.withValues(alpha: 0.4)),
                ),
                child: Text(_speedLabel,
                    style: TextStyle(color: kPrimary, fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text('听音频，选出你听到的「词块」', style: TextStyle(color: kTextSecondary)),
          const SizedBox(height: 12),
          IconButton(
            icon: Icon(Icons.volume_up, color: kPrimary, size: 40),
            onPressed: _play,
          ),
          if (_roundPassed)
            _RoundBanner(
              icon: Icons.check_circle,
              color: kUnlocked,
              text: '这轮听对了！',
            )
          else if (_revealed)
            _RoundBanner(
              icon: Icons.lightbulb,
              color: kPrimary,
              text: '没听出来也没关系，答案已标出，记住它',
            )
          else if (_wrongThisRound > 0)
            _RoundBanner(
              icon: Icons.hearing,
              color: kPrimary,
              text: '差一点，再听一遍试试',
            ),
          const SizedBox(height: 8),
          AnimatedContainer(
            duration: Motion.of(context).dur(150),
            curve: Curves.easeOut,
            transform: Matrix4.translationValues(_shake, 0, 0),
            child: Column(
              children: _options
                  .map((s) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: GestureDetector(
                          onTap: () => _pick(s),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 14),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: _roundPassed && s == widget.chunk.text
                                    ? kUnlocked
                                    : (_revealed && s == widget.chunk.text
                                        ? kUnlocked
                                        : (_revealed && s == _wrongText
                                            ? kError
                                            : kBorderStrong)),
                                width: (_roundPassed || _revealed) &&
                                        s == widget.chunk.text
                                    ? 2
                                    : 1,
                              ),
                              color: (_roundPassed || _revealed) &&
                                      s == widget.chunk.text
                                  ? kUnlocked.withValues(alpha: 0.12)
                                  : kBg.withValues(alpha: 0.5),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                if ((_roundPassed || _revealed) &&
                                    s == widget.chunk.text)
                                  Icon(Icons.check_circle,
                                      color: kUnlocked, size: 18),
                                if (_revealed && s == _wrongText)
                                  Icon(Icons.close, color: kError, size: 18),
                                if ((_roundPassed || _revealed) &&
                                    s == widget.chunk.text)
                                  const SizedBox(width: 6),
                                Text(s,
                                    textAlign: TextAlign.center,
                                    style:
                                        TextStyle(color: kText, fontSize: 17)),
                              ],
                            ),
                          ),
                        ),
                      ))
                  .toList(),
            ),
          ),
          if (_roundMissed && !_roundPassed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('答案已标出，记住它，点下方按钮继续',
                  style: TextStyle(color: kTextMuted, fontSize: 13)),
            ),
          const Spacer(),
          if (_roundPassed || _revealed)
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: kPrimary,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                // 未听出的一轮不计命中，直接进入下一轮。
                onPressed: _nextRound,
                child: Text(
                    _round < total - 1
                        ? '下一轮（${_nextSpeedLabel()}）'
                        : '完成听辨 · 下一步',
                    style: TextStyle(color: kOnPrimary, fontSize: 16)),
              ),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  /// TTS 不可用时的替代方案：看文本读一遍自评，流程照常继续（不计听辨星）。
  Widget _ttsFallbackView() {
    final cn = widget.chunk.meaningCN.trim();
    return Padding(
      key: const Key('listenTtsFallback'),
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          const SizedBox(height: 10),
          Icon(Icons.volume_off, color: kTextMuted, size: 36),
          const SizedBox(height: 8),
          Text('这台设备暂时无法朗读英文', style: TextStyle(color: kText, fontSize: 17)),
          const SizedBox(height: 6),
          Text(
              '听辨改为「看文本自评」：先看词块读一遍，再点完成。'
              '这一项不计听辨星，但学习流程会照常继续。',
              textAlign: TextAlign.center,
              style:
                  TextStyle(color: kTextSecondary, fontSize: 13, height: 1.5)),
          const SizedBox(height: 18),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
            decoration: BoxDecoration(
              color: kBg.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: kBorderStrong),
            ),
            child: Column(
              children: [
                Text(widget.chunk.text,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: kText,
                        fontSize: 20,
                        fontWeight: FontWeight.w600)),
                if (cn.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(cn,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: kTextSecondary, fontSize: 13)),
                ],
              ],
            ),
          ),
          const Spacer(),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              key: const Key('listenTtsFallbackDone'),
              style: ElevatedButton.styleFrom(
                backgroundColor: kPrimary,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              onPressed: _finishWithoutAudio,
              child: Text('我读完了，继续',
                  style: TextStyle(color: kOnPrimary, fontSize: 16)),
            ),
          ),
          TextButton(
            key: const Key('listenTtsRetry'),
            onPressed: _retryTts,
            child: Text('重试朗读', style: TextStyle(color: kTextMuted)),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  String _nextSpeedLabel() {
    final next = _rates[(_round + 1).clamp(0, _rates.length - 1)];
    if (next <= listenRateCut(kListenSlowRate, _scale) + 0.001) return '慢速';
    if (next >= listenRateCut(kListenFastRate, _scale) - 0.001) return '快速';
    return '常速';
  }
}

class _RoundBanner extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  const _RoundBanner(
      {required this.icon, required this.color, required this.text});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 6),
          Flexible(
            child: Text(text,
                textAlign: TextAlign.center,
                style: TextStyle(color: color, fontSize: 13)),
          ),
        ],
      );
}
