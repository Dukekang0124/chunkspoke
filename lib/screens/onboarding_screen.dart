import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/cefr_mapping.dart';
import '../services/loaders.dart';
import '../ui/theme.dart';
import '../ui/motion.dart';
import 'ftue.dart';
import 'nav.dart';
import 'tts_gate.dart';

/// 新手引导（P0-二）：首次启动 3 屏滑动引导，可跳过。
/// 完成 / 跳过 → 记录 onboardingDone，返回主流程。
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final PageController _pc = PageController();
  int _page = 0;
  static const int _last = 3;
  /// 阶段4 G2：本屏选择的英语水平。只在用户主动点选时落 kv，
  /// 跳过/不选择不写任何值，也不改变已有偏好。
  ProductLevel? _selectedCefr;

  Future<void> _selectCefr(ProductLevel? level) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    setState(() => _selectedCefr = level);
    if (level == null) {
      await p.clearUserCefr();
      return;
    }
    await p.setUserCefr(level);
    await p.logEvent('user_cefr_selected', {'level': productLevelKey(level)});
  }

  Future<void> _goNext(bool finished) async {
    final p = Provider.of<ProgressService>(context, listen: false);
    // 在置位前读取：已做过技术前置(FTUE)的回流用户直接进主流程，
    // 否则引导后进入 FTUE（麦克风授权 + 引擎预热），再到 AppNav。
    final alreadyFtue = p.seenFtue;
    await p.setOnboardingDone();
    await p.logEvent(finished ? 'onboarding_complete' : 'onboarding_skip');
    if (!mounted) return;
    // 首用即做 TTS 预检：缺失引擎/英文语音时先在引导页说明，不等到朗读时裸报错。
    final target = TtsGate(
      child: alreadyFtue ? const AppNav() : const FtueScreen(),
    );
    Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => target));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      body: SafeArea(
        child: Column(
          children: [
            Align(
              alignment: Alignment.topRight,
              child: TextButton(
                onPressed: () => _goNext(false),
                child: Text('跳过',
                    style: TextStyle(color: kTextMuted, fontSize: 15)),
              ),
            ),
            Expanded(
              child: PageView(
                controller: _pc,
                onPageChanged: (i) => setState(() => _page = i),
                children: [
                  const _Page(
                    emoji: '🧩',
                    title: '还在一个单词一个单词地背？',
                    subtitle: '背了 1000 个单词，开口还是不会说？',
                    visual: _ScatterVisual(),
                  ),
                  const _Page(
                    emoji: '🔗',
                    title: 'ChunkSpoke 教你「词块」学习法',
                    subtitle: '像母语者一样，一次掌握一整串表达，直接开口说句子',
                    visual: _SentenceVisual(),
                  ),
                  const _Page(
                    emoji: '🚀',
                    title: '每天 5 分钟，从跟读到造句',
                    subtitle: '学完词块 → 自由组合 → 真正开口',
                    visual: _RocketVisual(),
                  ),
                  _Page(
                    emoji: '🎯',
                    title: '你现在大概在什么水平？',
                    subtitle: '只用于推荐内容，随时可以在设置里改；也可以先不选。',
                    visual: _LevelChoiceVisual(
                      selected: _selectedCefr,
                      onSelect: _selectCefr,
                    ),
                  ),
                ],
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(
                  _last + 1,
                  (i) => Container(
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: _page == i ? 22 : 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: _page == i ? kPrimary : kBorderStrong,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      )),
            ),
            const SizedBox(height: 18),
            if (_page < _last)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: kPrimary,
                      foregroundColor: kOnPrimary,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => _pc.nextPage(
                        duration: Motion.of(context).dur(300),
                        curve: Curves.easeInOut),
                    child: const Text('下一步',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  ),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: kPrimary,
                          foregroundColor: kOnPrimary,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                        onPressed: () => _goNext(true),
                        child: const Text('开始学习',
                            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text('全部内容在本机离线可用 · 不需要账号',
                        style: TextStyle(color: kTextFaint, fontSize: 12)),
                  ],
                ),
              ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

class _Page extends StatelessWidget {
  final String emoji;
  final String title;
  final String subtitle;
  final Widget visual;
  const _Page(
      {required this.emoji,
      required this.title,
      required this.subtitle,
      required this.visual});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            visual,
            const SizedBox(height: 28),
            Text(emoji, style: const TextStyle(fontSize: 40)),
            const SizedBox(height: 12),
            Text(title,
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: kText, fontSize: 24, fontWeight: FontWeight.w800)),
            const SizedBox(height: 12),
            Text(subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(color: kTextSecondary, fontSize: 15)),
          ],
        ),
      );
}

/// 屏1：散落的单词碎片。
class _ScatterVisual extends StatelessWidget {
  const _ScatterVisual();
  @override
  Widget build(BuildContext context) {
    const chips = ['apple', 'run', 'book', 'happy', 'go', 'cat'];
    return SizedBox(
      height: 120,
      child: Stack(
        children: [
          for (var i = 0; i < chips.length; i++)
            Positioned(
              left: (i * 47.0) % 240,
              top: (i * 31.0) % 80,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: kBorderSoft,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: kBorderStrong),
                ),
                child: Text(chips[i],
                    style: TextStyle(color: kTextMuted, fontSize: 14)),
              ),
            ),
        ],
      ),
    );
  }
}

/// 屏2：词块拼成句子。
class _SentenceVisual extends StatelessWidget {
  const _SentenceVisual();
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: kCard,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: kPrimary.withValues(alpha: 0.5)),
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final w in ['I', 'would', 'like', 'to', 'book', 'a', 'table'])
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: kPrimary.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: kPrimary.withValues(alpha: 0.6)),
                ),
                child: Text(w,
                    style: TextStyle(color: kPrimary, fontWeight: FontWeight.w600)),
              ),
          ],
        ),
      );
}

/// 屏3：起飞。
class _RocketVisual extends StatelessWidget {
  const _RocketVisual();
  @override
  Widget build(BuildContext context) => Container(
        width: 96,
        height: 96,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
              colors: [kPrimary, kUnlocked],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight),
        ),
        child: const Center(
            child: Text('🚀', style: TextStyle(fontSize: 48))),
      );
}

/// 屏4（阶段4 G2）：产品四级水平选择。四级来自 G1 单源，不在此写死档位。
/// 「先不选」是显式清空偏好，不是第五档，也不阻挡进入学习。
class _LevelChoiceVisual extends StatelessWidget {
  final ProductLevel? selected;
  final ValueChanged<ProductLevel?> onSelect;
  const _LevelChoiceVisual({required this.selected, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 10,
      runSpacing: 10,
      children: [
        for (final level in productLevels)
          ChoiceChip(
            label: Text(productLabel(level)),
            selected: selected == level,
            selectedColor: kPrimary.withValues(alpha: 0.25),
            side: BorderSide(color: selected == level ? kPrimary : kBorderStrong),
            onSelected: (_) => onSelect(level),
          ),
        ChoiceChip(
          label: const Text('先不选'),
          selected: selected == null,
          side: BorderSide(color: selected == null ? kPrimary : kBorderStrong),
          onSelected: (_) => onSelect(null),
        ),
      ],
    );
  }
}
