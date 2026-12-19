import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import '../ui/theme.dart';

/// GPLv3 全文与源码获取要约：eSpeak NG 数据及 APK 内静态链接代码的合规入口。
class LegalScreen extends StatelessWidget {
  const LegalScreen({super.key});

  Future<List<String>> _load() async {
    final base = await Future.wait([
      rootBundle.loadString('assets/legal/LICENSE-GPLv3.txt'),
      rootBundle.loadString('assets/legal/SOURCE-OFFER.txt'),
      rootBundle.loadString('assets/legal/VOICE-PACK-NOTICE.txt'),
    ]);
    // Piper 要求「发布音色时随附其 MODEL_CARD」：kristin 的模型卡与组件声明同页展示。
    var card = '';
    try {
      card = await rootBundle
          .loadString('assets/legal/MODEL_CARD-kristin-medium.txt');
    } catch (_) {}
    if (card.trim().isEmpty) return base;
    return [
      base[0],
      base[1],
      '${base[2]}\n\n'
          '──────────────────────────────\n'
          'MODEL_CARD · en_US-kristin-medium（Piper / LibriVox 公有领域）\n'
          '──────────────────────────────\n\n$card',
    ];
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        backgroundColor: kBg,
        appBar: AppBar(
          title: const Text('开源许可与源码'),
          bottom: TabBar(
            indicatorColor: kPrimary,
            labelColor: kText,
            unselectedLabelColor: kTextMuted,
            tabs: const [
              Tab(text: 'GPLv3 全文'),
              Tab(text: '源码要约'),
              Tab(text: '组件声明'),
            ],
          ),
        ),
        body: FutureBuilder<List<String>>(
          future: _load(),
          builder: (context, snap) {
            if (snap.hasError) {
              return Center(
                child: Text('许可文本读取失败，请重新打开',
                    style: TextStyle(color: kTextMuted)),
              );
            }
            final data = snap.data;
            if (data == null) {
              return const Center(child: CircularProgressIndicator());
            }
            return TabBarView(
              children: [
                _textPage(data[0]),
                _textPage(data[1]),
                _textPage(data[2]),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _textPage(String text) => SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          text,
          style: TextStyle(
              color: kTextSecondary, fontSize: 12, height: 1.5),
        ),
      );
}
