import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'system_control.dart';

/// 一段时间窗口内的渲染与 CPU 统计快照。
class PerfSnapshot {
  /// 窗口内实测帧率（帧数 / 窗口秒数）。
  final double fps;

  /// 窗口内「超时帧」数量：一帧总耗时超过 1.5 个刷新间隔即记一次。
  final int jank;

  /// 窗口内参与统计的帧数。
  final int frames;

  /// build（Dart 侧）平均 / 峰值毫秒。
  final double buildAvg;
  final double buildMax;

  /// raster（GPU / 光栅线程）平均 / 峰值毫秒。
  final double rasterAvg;
  final double rasterMax;

  /// 本进程 CPU 占用（整机百分比，已按核心数折算）。< 0 表示读不到。
  final double cpu;

  /// 显示器刷新率，用于解释阈值。
  final double refreshRate;

  const PerfSnapshot({
    this.fps = 0,
    this.jank = 0,
    this.frames = 0,
    this.buildAvg = 0,
    this.buildMax = 0,
    this.rasterAvg = 0,
    this.rasterMax = 0,
    this.cpu = -1,
    this.refreshRate = 60,
  });

  static const PerfSnapshot empty = PerfSnapshot();
}

/// 帧耗时采样器。
///
/// 为什么需要它：用户反馈「Windows 上整机 UI 有节奏地卡一下、CPU 会跳高」，
/// 但代码里**没有任何**周期性任务（唯一的 2 秒 Timer 只在局域网共享页跑）。
/// 这种时候继续改代码就是碰运气，必须先量出来卡在哪一环：
///
/// - `build` 高 → Dart 侧在干活（setState / 重建大树 / json 编码）
/// - `raster` 高 → GPU 侧（大纹理、模糊、裁剪、阴影）
/// - 两者都低却掉帧 → 平台线程被别的东西抢占（系统合成器 / 别的进程）
/// - `cpu` 与卡顿同步跳高 → 是**本进程**在烧 CPU；不跳 → 是进程外的因素
///
/// 用 [SchedulerBinding.addTimingsCallback] 拿真实 FrameTiming，它带
/// buildDuration / rasterDuration / totalSpan，是引擎实测值，不是估算。
class PerfMonitor {
  PerfMonitor._();

  static final PerfMonitor instance = PerfMonitor._();

  /// 统计窗口。3 秒足够看出「有节奏地卡」，又不会把瞬时抖动抹平。
  static const Duration window = Duration(seconds: 3);

  /// 采样节流：500ms 刷一次界面，避免 HUD 自己变成负担。
  static const Duration _tickInterval = Duration(milliseconds: 500);

  /// CPU 采样间隔：两次 GetProcessTimes 求差才有效，1 秒一次足够。
  static const int _cpuEveryTicks = 2;

  final ValueNotifier<PerfSnapshot> snapshot =
      ValueNotifier<PerfSnapshot>(PerfSnapshot.empty);

  final List<_Sample> _samples = <_Sample>[];

  bool _running = false;
  Timer? _ticker;
  int _tick = 0;
  double _cpu = -1;
  bool _cpuInFlight = false;

  bool get running => _running;

  void start() {
    if (_running) return;
    _running = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    _ticker = Timer.periodic(_tickInterval, (_) => _collect());
  }

  void stop() {
    if (!_running) return;
    _running = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    _ticker?.cancel();
    _ticker = null;
    _samples.clear();
    snapshot.value = PerfSnapshot.empty;
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_running) return;
    final now = DateTime.now().microsecondsSinceEpoch;
    for (final t in timings) {
      _samples.add(
        _Sample(
          at: now,
          build: t.buildDuration.inMicroseconds / 1000.0,
          raster: t.rasterDuration.inMicroseconds / 1000.0,
          total: t.totalSpan.inMicroseconds / 1000.0,
        ),
      );
    }
    // 只留窗口内的样本，长跑不会无限增长
    final cutoff = now - window.inMicroseconds;
    var drop = 0;
    while (drop < _samples.length && _samples[drop].at < cutoff) {
      drop++;
    }
    if (drop > 0) _samples.removeRange(0, drop);
  }

  Future<void> _collect() async {
    _tick++;
    if (_tick % _cpuEveryTicks == 0 && !_cpuInFlight) {
      _cpuInFlight = true;
      // 读不到就保持上一次的值（-1 表示一直读不到）
      final value = await SystemControl.processCpuPercent();
      _cpuInFlight = false;
      if (value >= 0) _cpu = value;
    }
    if (!_running) return;

    final refresh = _refreshRate();
    // 一帧允许有一个刷新间隔的余量，再超就是真的吞了帧
    final jankLimit = (1000.0 / refresh) * 1.5;

    var frames = 0;
    var jank = 0;
    var buildSum = 0.0;
    var rasterSum = 0.0;
    var buildMax = 0.0;
    var rasterMax = 0.0;
    for (final s in _samples) {
      frames++;
      buildSum += s.build;
      rasterSum += s.raster;
      if (s.build > buildMax) buildMax = s.build;
      if (s.raster > rasterMax) rasterMax = s.raster;
      if (s.total > jankLimit) jank++;
    }

    snapshot.value = PerfSnapshot(
      fps: frames == 0 ? 0 : frames / (window.inMilliseconds / 1000.0),
      jank: jank,
      frames: frames,
      buildAvg: frames == 0 ? 0 : buildSum / frames,
      buildMax: buildMax,
      rasterAvg: frames == 0 ? 0 : rasterSum / frames,
      rasterMax: rasterMax,
      cpu: _cpu,
      refreshRate: refresh,
    );
  }

  /// 取显示器刷新率。取不到就按 60Hz 处理（阈值只是参考值）。
  double _refreshRate() {
    final view = SchedulerBinding.instance.platformDispatcher.implicitView;
    final rate = view?.display.refreshRate ?? 60;
    return rate < 1 ? 60 : rate;
  }
}

class _Sample {
  final int at;
  final double build;
  final double raster;
  final double total;

  const _Sample({
    required this.at,
    required this.build,
    required this.raster,
    required this.total,
  });
}
