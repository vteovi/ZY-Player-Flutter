import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/site.dart';
import '../providers/app_state.dart';
import 'http_service.dart';

/// 视频源可用性检测的**后台执行者**。
///
/// 以前「检测全部」写在 `_SitePageState` 里：一旦用户返回首页 / 切到别的 Tab，
/// 这个 State 就被 dispose，`if (!mounted) return;` 直接把整批检测掐断，
/// 已经跑掉的一半也白跑。现在改成进程内单例 + `ChangeNotifier`：
///
/// - 检测在 service 里跑，**不持有任何 BuildContext**，页面销毁与否都不影响；
/// - 页面只做「订阅 + 渲染」，重新进来时看到的是正在进行中的进度；
/// - 每轮批量检测结束（以及单条检测）会把结论落盘，下次打开源管理直接显示，
///   不需要再点一次「检测全部」。
class SiteCheckService extends ChangeNotifier {
  SiteCheckService._();

  static final SiteCheckService instance = SiteCheckService._();

  /// 落盘位置：`ZY-site-check-last` -> JSON
  /// `{"at": 毫秒时间戳, "items": {"<siteKey>": [health, "结论", 毫秒]}}`
  ///
  /// 只存检测结论本身，不存源的任何字段 —— 源还是以 site 库为准，
  /// 结论对不上的 key 在渲染时按「没检测过」处理。
  static const String _prefsKey = 'ZY-site-check-last';

  /// 单次批量检测的并发请求数。
  ///
  /// 实测（`?ac=list`、浏览器 UA）：单请求中位 1.4 秒、最慢 3.4 秒，串行 18.6 秒；
  /// 并发 4 约 12 秒，**并发 8 稳定在 4 秒上下**。再往上反而变慢 ——
  /// 目标站限流和本机带宽都会拖后腿，8 是甜点。
  static const int concurrency = 8;

  bool _running = false;

  /// 是否有一轮批量检测正在跑（页面销毁也在跑）
  bool get running => _running;

  int _done = 0;
  int get done => _done;
  int _total = 0;
  int get total => _total;

  final Map<String, SiteCheckResult> _results = <String, SiteCheckResult>{};

  /// 只读视图（惰性建一次，不要在每个 getter 里 Map.unmodifiable —— 那会
  /// 每次调用都整表复制一遍，列表几十条时每帧要复制几十次）
  late final Map<String, SiteCheckResult> _resultsView =
      UnmodifiableMapView<String, SiteCheckResult>(_results);

  /// siteKey -> 最近一次检测结论（含上次会话落盘读回来的）
  Map<String, SiteCheckResult> get results => _resultsView;

  final Set<String> _busy = <String>{};

  late final Set<String> _busyView = UnmodifiableSetView<String>(_busy);

  /// 正在检测中的源（单条与批量共用，条目上转小圈）
  Set<String> get busy => _busyView;

  DateTime? _checkedAt;

  /// 这一批结论的产生时间（批量检测结束时写入；从磁盘读回来时是上次的时间）
  DateTime? get checkedAt => _checkedAt;

  String _lastSummary = '';

  /// 上一轮批量检测的处置说明（自动停用 / 启用），供页面弹提示
  String get lastSummary => _lastSummary;

  bool _loaded = false;

  /// 从磁盘读回上一次的检测结论（只读一次，幂等）。
  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final at = decoded['at'];
      if (at is int) {
        _checkedAt = DateTime.fromMillisecondsSinceEpoch(at);
      }
      final items = decoded['items'];
      if (items is Map) {
        items.forEach((key, value) {
          if (key is! String || value is! List || value.length < 3) return;
          final h = value[0];
          if (h is! int || h < 0 || h >= SiteHealth.values.length) return;
          _results[key] = SiteCheckResult(
            SiteHealth.values[h],
            value[1] is String ? value[1] as String : '',
            value[2] is int ? value[2] as int : 0,
          );
        });
      }
      if (_results.isNotEmpty) notifyListeners();
    } catch (_) {
      // 落盘数据坏了就当没有：检测结论是缓存，不值得为它报错
    }
  }

  /// 把结论写回磁盘（时间戳沿用 [_checkedAt]，没有就用当前时间）。
  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final at = (_checkedAt ?? DateTime.now()).millisecondsSinceEpoch;
      final items = <String, dynamic>{};
      _results.forEach((key, r) {
        items[key] = <dynamic>[r.health.index, r.message, r.ms];
      });
      await prefs.setString(
        _prefsKey,
        jsonEncode(<String, dynamic>{'at': at, 'items': items}),
      );
    } catch (_) {
      // 写不进去不影响本轮结果（内存里还有），下次检测会再写一次
    }
  }

  /// 单条检测：结果同样进 [_results] 并落盘。
  Future<void> checkOne(AppState app, Site site) async {
    if (_busy.contains(site.key)) return;
    _busy.add(site.key);
    notifyListeners();
    SiteCheckResult result;
    try {
      result = await HttpService.instance.checkSite(site);
    } catch (e) {
      result = SiteCheckResult(
        SiteHealth.fail,
        HttpService.describeRequestError(e),
        0,
      );
    }
    _busy.remove(site.key);
    // 检测期间源可能被删了 —— 过期结果直接丢掉
    if (app.siteOf(site.key) != null) {
      _results[site.key] = result;
    }
    notifyListeners();
    // 时间戳沿用上一轮批量检测的，单条检测不改变「上次检测时间」
    unawaited(_save());
  }

  /// 检测全部源。**调用方不要 await**（页面可以随时离开），进度通过
  /// [ChangeNotifier] 通知。
  ///
  /// 两条提速主线：**并发**（8 路）与**按接口归组**（同一域名只测一次）。
  Future<void> checkAll(AppState app) async {
    if (_running) return;
    final list = app.sites;
    if (list.isEmpty) return;

    _running = true;
    _done = 0;
    _total = list.length;
    _results.clear();
    _busy.clear();
    _lastSummary = '';
    notifyListeners();

    // 归组：同接口的源共用一个检测结论（一批配置里常常几十个源只有几个接口）
    final groups = <String, List<Site>>{};
    for (final s in list) {
      groups.putIfAbsent(_probeKey(s), () => <Site>[]).add(s);
    }
    final tasks = groups.values.toList();

    var next = 0;
    var lastSave = DateTime.now();

    Future<void> worker() async {
      while (true) {
        // next++ 在 await 之前同步完成，多 worker 之间不会拿到同一个下标
        if (next >= tasks.length) return;
        final group = tasks[next++];
        for (final s in group) {
          _busy.add(s.key);
        }
        notifyListeners();

        SiteCheckResult result;
        try {
          result = await HttpService.instance.checkSite(group.first);
        } catch (e) {
          // 检测自身出错只影响这一组，不能让它把整个批量打断
          result = SiteCheckResult(
            SiteHealth.fail,
            HttpService.describeRequestError(e),
            0,
          );
        }

        for (final s in group) {
          _busy.remove(s.key);
          // 源已被删（清除死站 / 清空所有源）就不写结果，只推进进度
          if (app.siteOf(s.key) != null) {
            _results[s.key] = result;
          }
        }
        _done += group.length;
        notifyListeners();

        // 中途每隔几秒落一次盘：检测几十个源要几十秒，用户这时候切走 / 杀进程
        // 也不至于把已经测出来的结论全丢了
        final now = DateTime.now();
        if (now.difference(lastSave).inSeconds >= 4) {
          lastSave = now;
          _checkedAt = now;
          unawaited(_save());
        }
      }
    }

    try {
      final workers =
          tasks.length < concurrency ? tasks.length : concurrency;
      await Future.wait(List<Future<void>>.generate(workers, (_) => worker()));
    } finally {
      // 进度 / 标记必须复位，否则一次异常就让界面永远停在「检测中」
      _busy.clear();
      _running = false;
      _checkedAt = DateTime.now();
      notifyListeners();
    }

    // 检测结束后统一整理启用状态（不在中途写库，避免并发整库读改写互相覆盖）：
    //  - **彻底不可用（fail）**且当前启用的源 → 自动停用
    //  - 可用（ok）且当前停用的源 → 自动启用
    //
    // 存疑（warn，"接口能连通但没返回片单"）**不动**：很多采集站的 `ac=list`
    // 本来就只吐分类，judge 成 warn 的源往往还能正常播放，自动停用会把它们
    // 从首页站点列表里悄悄拿掉 —— 用户看到的就是「检测一下源就少了」。
    final toDisable = app.sites
        .where((s) =>
            s.isActive &&
            _results.containsKey(s.key) &&
            _results[s.key]!.health == SiteHealth.fail)
        .toList();
    final toEnable = app.sites
        .where((s) =>
            !s.isActive &&
            _results.containsKey(s.key) &&
            _results[s.key]!.ok)
        .toList();
    if (toDisable.isNotEmpty) {
      await app.setSitesActive(toDisable, false);
    }
    if (toEnable.isNotEmpty) {
      await app.setSitesActive(toEnable, true);
    }

    // 重排：可用源排到前面，不可用（warn/fail）排到后面，没检测的放最后。
    final available = <Site>[];
    final unavailable = <Site>[];
    final undetected = <Site>[];
    for (final s in app.sites) {
      final r = _results[s.key];
      if (r == null) {
        undetected.add(s);
      } else if (r.ok || r.health == SiteHealth.warn) {
        available.add(s);
      } else {
        unavailable.add(s);
      }
    }
    await app.reorderSites(<Site>[...available, ...unavailable, ...undetected]);

    final parts = <String>[];
    if (toDisable.isNotEmpty) parts.add('停用 ${toDisable.length} 个失效源');
    if (toEnable.isNotEmpty) parts.add('启用 ${toEnable.length} 个可用源');
    _lastSummary = parts.isEmpty ? '' : '${parts.join('，')}，并将可用源排到前面';

    _checkedAt = DateTime.now();
    await _save();
    notifyListeners();
  }

  /// 丢掉这些源的检测结论（源被删 / 接口被改过）
  void forget(Iterable<String> keys) {
    var changed = false;
    for (final key in keys) {
      if (_results.remove(key) != null) changed = true;
      _busy.remove(key);
    }
    if (changed) {
      notifyListeners();
      unawaited(_save());
    }
  }

  /// 清空全部结论（源被清空时用）
  void clearResults() {
    if (_results.isEmpty && _busy.isEmpty) return;
    _results.clear();
    _busy.clear();
    _checkedAt = null;
    notifyListeners();
    unawaited(_save());
  }

  /// 去重键：同一个接口（协议 + 域名 + 路径）只检测一次。
  ///
  /// 第三方配置里很常见「一个 api.php 派生出十几个源」（只差分类参数），
  /// 逐个请求纯属重复；查询串不参与键，因为检测只关心可达性。
  static String _probeKey(Site site) {
    final api = site.api.trim();
    if (api.isEmpty) return 'empty:${site.key}';
    try {
      final uri = Uri.parse(api);
      if (uri.host.isNotEmpty) {
        return '${uri.scheme}://${uri.host}${uri.path}';
      }
    } catch (_) {
      // 解析不了就退回原串，至少完全相同的地址还能合并
    }
    return 'raw:$api';
  }
}
