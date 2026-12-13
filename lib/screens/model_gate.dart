import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/loaders.dart';
import '../services/vosk_engine.dart';
import '../services/vosk_model.dart';
import '../ui/theme.dart';

/// 模型引导（1.10.4）：**不再阻塞进入 App**。
///
/// 旧行为把 39MB 模型下载放在引导之前，无网/弱网用户会卡在重试页。
/// 现在本组件只负责：
///  - 启动时后台预热 [SpeechEngine.init]；
///  - 首次失败时给「后台重试 / 手动重试 / 先继续使用」三条路径；
///  - 失败后按退避自动重试，App 回前台也再试一次（网络恢复即自动启用离线识别）。
/// 进入 App 与六步流程不依赖模型就绪：跟读/开口在模型未就绪时走打字+自评兜底。
class ModelGate extends StatefulWidget {
  final Widget child;

  /// 测试注入；生产恒为 [SpeechEngine.instance]。
  final SpeechEngine? engine;

  const ModelGate({super.key, required this.child, this.engine});

  @override
  State<ModelGate> createState() => _ModelGateState();
}

class _ModelGateState extends State<ModelGate> with WidgetsBindingObserver {
  late final SpeechEngine _engine = widget.engine ?? SpeechEngine.instance;
  late EngineState _state = _engine.state;
  Timer? _retryTimer;
  bool _noticeShown = false;
  bool _manualOpen = false;
  bool _paused = false;
  bool _retryInFlight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _engine.stateListenable.addListener(_onState);
    // 首帧前不弹任何东西；启动预热本身是异步的，不挡 child 渲染。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensure();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _engine.stateListenable.removeListener(_onState);
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _paused = true;
      _retryTimer?.cancel();
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _paused = false;
      // 网络恢复 / 系统回收后回前台：立刻补一次，不重置已下载的分块。
      if (_state != EngineState.ready) _backgroundRetry();
    }
  }

  void _onState() {
    final next = _engine.state;
    if (!mounted || next == _state) return;
    setState(() => _state = next);
    if (next == EngineState.ready) {
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    if (next == EngineState.failed) {
      _scheduleRetry();
      _maybeShowNotice();
    }
  }

  Future<void> _ensure() async {
    if (_state == EngineState.ready) return;
    ProgressService? analytics;
    try {
      analytics = Provider.of<ProgressService>(context, listen: false);
      analytics
          .logEvent('model_gate_try', {'retry': false, 'mode': 'background'});
    } catch (_) {}
    final ok = await _engine.init();
    analytics?.logEvent('model_gate_result',
        {'ok': ok, 'err': _engine.lastError, 'mode': 'background'});
    if (!ok && mounted) {
      // engine 可能在进入本页前就已 failed（状态不再变化 → 监听器不触发）。
      _scheduleRetry();
      _maybeShowNotice();
    }
  }

  Future<void> _backgroundRetry() async {
    if (_retryInFlight || _state == EngineState.ready) return;
    _retryInFlight = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    try {
      await _engine.init(); // init 自带并发保护；不重置已落盘分块。
    } finally {
      _retryInFlight = false;
    }
    if (!mounted) return;
    if (_state == EngineState.failed) _scheduleRetry();
  }

  /// 失败后自动重试（网络恢复即自动启用）。只在 App 前台跑，避免后台耗电。
  void _scheduleRetry() {
    if (_paused || _retryTimer != null || _state == EngineState.ready) return;
    _retryTimer = Timer(const Duration(seconds: 60), () {
      _retryTimer = null;
      if (!mounted) return;
      _backgroundRetry();
    });
  }

  void _maybeShowNotice() {
    if (_noticeShown || _manualOpen || !mounted) return;
    _noticeShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showFailureNotice();
    });
  }

  Future<void> _showFailureNotice() async {
    if (!mounted) return;
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        title: Text('离线语音模型还没就绪', style: TextStyle(color: kText, fontSize: 17)),
        content: Text(
          '不影响进入 App 和文字练习。跟读/开口可以先用「打字 + 自评」完成；'
          '连网后会在后台自动重试，好了就会自动启用离线识别。',
          style: TextStyle(color: kTextSecondary, fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'continue'),
            child: Text('先继续使用', style: TextStyle(color: kTextMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'background'),
            child: Text('后台重试', style: TextStyle(color: kPrimary)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'manual'),
            child: Text('手动重试', style: TextStyle(color: kPrimary)),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'background':
        _backgroundRetry();
        _toast('已转入后台重试，完成后自动启用离线识别');
        break;
      case 'manual':
        await _openManual();
        break;
      default:
        break; // 先继续使用：什么都不做，等自动重试。
    }
  }

  Future<void> _openManual() async {
    if (_manualOpen || !mounted) return;
    _manualOpen = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ManualModelDialog(engine: _engine),
    );
    _manualOpen = false;
    if (!mounted) return;
    if (_state == EngineState.ready) {
      _toast('离线语音模型已就绪');
    } else if (_state == EngineState.failed) {
      _scheduleRetry();
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(text), duration: const Duration(seconds: 2)));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 手动重试：展示真实下载进度；关闭后下载继续在后台跑。
class _ManualModelDialog extends StatefulWidget {
  final SpeechEngine engine;
  const _ManualModelDialog({required this.engine});

  @override
  State<_ManualModelDialog> createState() => _ManualModelDialogState();
}

class _ManualModelDialogState extends State<_ManualModelDialog> {
  EngineState _state = EngineState.unknown;
  ModelProgress? _progress;
  String? _error;
  StreamSubscription<ModelProgress>? _sub;
  bool _running = false;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _state = widget.engine.state;
    widget.engine.stateListenable.addListener(_onState);
    _run();
  }

  @override
  void dispose() {
    widget.engine.stateListenable.removeListener(_onState);
    _sub?.cancel();
    super.dispose();
  }

  void _onState() {
    if (!mounted) return;
    final next = widget.engine.state;
    setState(() {
      _state = next;
      _error = widget.engine.lastError;
    });
    if (next == EngineState.ready && !_closed) {
      _closed = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  Future<void> _run({bool reset = false}) async {
    if (_running) return;
    _running = true;
    try {
      if (reset && _state == EngineState.failed) {
        await widget.engine.prepareRetry();
      }
      try {
        final stream = await widget.engine.ensureProgressStream();
        await _sub?.cancel();
        _sub = stream.listen((p) {
          if (mounted) setState(() => _progress = p);
        });
      } catch (_) {}
      final ok = await widget.engine.init();
      if (!mounted) return;
      setState(() {
        _state = widget.engine.state;
        _error = ok ? null : widget.engine.lastError;
      });
    } finally {
      _running = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloading = _state == EngineState.downloading ||
        _state == EngineState.extracting ||
        _state == EngineState.loading ||
        _state == EngineState.unknown;
    final p = _progress;
    final total = p?.total ?? 0;
    final received = p?.received ?? 0;
    final percent =
        total > 0 ? (received / total * 100).clamp(0.0, 100.0) : 0.0;
    return AlertDialog(
      backgroundColor: kCard,
      title: Text('下载离线语音模型', style: TextStyle(color: kText, fontSize: 17)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _state == EngineState.ready
                ? '已就绪'
                : _state == EngineState.failed
                    ? (_error ?? '下载失败')
                    : '首次约 39MB，失败可续传，不会丢失已下载部分。',
            style: TextStyle(color: kTextSecondary, fontSize: 13, height: 1.5),
          ),
          if (downloading) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(
              value: total > 0 ? received / total : null,
              minHeight: 8,
              backgroundColor: kBorder,
              color: kPrimary,
            ),
            const SizedBox(height: 8),
            Text(
              total > 0
                  ? '${percent.toStringAsFixed(1)}%  ·  ${_fmtBytes(received)} / ${_fmtBytes(total)}'
                  : '正在连接下载源…',
              style: TextStyle(color: kTextMuted, fontSize: 12),
            ),
          ],
          const SizedBox(height: 10),
          Text('关闭这个窗口不会中断下载；完成后自动启用。',
              style: TextStyle(color: kTextFaint, fontSize: 11)),
        ],
      ),
      actions: [
        if (_state == EngineState.failed)
          TextButton(
            onPressed: _running ? null : () => _run(reset: true),
            child: Text('重新下载', style: TextStyle(color: kPrimary)),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_state == EngineState.ready ? '完成' : '转到后台',
              style: TextStyle(color: kTextMuted)),
        ),
      ],
    );
  }
}

String _fmtBytes(int b) {
  if (b >= 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  if (b >= 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
  return '$b B';
}
