import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/app_state.dart';
import '../services/perf_monitor.dart';

/// 左上角的性能信息浮层。
///
/// 只在 设置 → 关于 → 「版本更新」**长按**时打开（见 `me_page.dart`），
/// 开关状态持久化在 `AppConfig.showPerfHud`，关掉 App 也不会自己冒出来。
///
/// 为什么做成浮层而不是日志：卡顿是「看到才知道」的问题，浮层可以和画面
/// 同时观察。看的是三件事：
/// 1. `FPS` 是否稳定在刷新率附近；
/// 2. 卡的那一下 `build` 还是 `raster` 变大 —— 前者是 Dart 在干活，后者是 GPU；
/// 3. 同一时刻 `CPU` 是否跟着跳 —— 跟着跳是本进程的问题，不跳就是进程外。
class PerfHudOverlay extends StatefulWidget {
  const PerfHudOverlay({super.key});

  @override
  State<PerfHudOverlay> createState() => _PerfHudOverlayState();
}

class _PerfHudOverlayState extends State<PerfHudOverlay> {
  bool _on = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final on = context.select<AppState, bool>((s) => s.config.showPerfHud);
    if (on == _on) return;
    _on = on;
    // 开关即启停采样：关掉后不再有 timings 回调，也不再有 CPU 轮询
    if (on) {
      PerfMonitor.instance.start();
    } else {
      PerfMonitor.instance.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_on) return const SizedBox.shrink();
    return Positioned(
      left: 8,
      top: 8,
      child: IgnorePointer(
        child: ValueListenableBuilder<PerfSnapshot>(
          valueListenable: PerfMonitor.instance.snapshot,
          builder: (context, s, _) => _HudCard(snapshot: s),
        ),
      ),
    );
  }
}

class _HudCard extends StatelessWidget {
  final PerfSnapshot snapshot;

  const _HudCard({required this.snapshot});

  @override
  Widget build(BuildContext context) {
    final s = snapshot;
    // 帧率低于刷新率的 80% 就标红，一眼能看出「现在在掉帧」
    final lowFps = s.fps > 0 && s.fps < s.refreshRate * 0.8;
    final fpsColor = lowFps ? const Color(0xFFFF8A80) : const Color(0xFF9CF5A6);
    final jankColor =
        s.jank > 2 ? const Color(0xFFFFC46B) : const Color(0xFFB9C2CC);
    final cpu = s.cpu < 0 ? '—' : '${s.cpu.toStringAsFixed(1)}%';
    final style = TextStyle(
      fontSize: 10,
      height: 1.5,
      color: const Color(0xFFCFD8DC),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xB3000000),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'FPS ${s.fps.toStringAsFixed(1)} / ${s.refreshRate.round()}Hz',
              style: style.copyWith(color: fpsColor, fontWeight: FontWeight.w600),
            ),
            Text(
              '掉帧 ${s.jank}/${s.frames} 帧·3s',
              style: style.copyWith(color: jankColor),
            ),
            Text(
              'build ${s.buildAvg.toStringAsFixed(1)}/${s.buildMax.toStringAsFixed(0)}ms',
              style: style,
            ),
            Text(
              'raster ${s.rasterAvg.toStringAsFixed(1)}/${s.rasterMax.toStringAsFixed(0)}ms',
              style: style,
            ),
            Text('CPU $cpu', style: style),
          ],
        ),
      ),
    );
  }
}
