import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';

import '../models/site.dart';
import '../models/video.dart';
import '../services/http_service.dart';
import '../services/source_import.dart';
import '../services/system_control.dart';
import '../services/zy_database.dart';
import '../utils/constants.dart';

/// 全应用共享状态：视频源、收藏、历史、配置
class AppState extends ChangeNotifier {
  bool _ready = false;
  bool get ready => _ready;

  List<Site> _sites = <Site>[];
  List<Site> get sites => List.unmodifiable(_sites);

  /// 启用的视频源，首页站点下拉只用这些
  List<Site> get activeSites =>
      _sites.where((s) => s.isActive).toList(growable: false);

  AppConfig _config = const AppConfig();
  AppConfig get config => _config;

  List<RecordItem> _stars = <RecordItem>[];
  List<RecordItem> get stars => List.unmodifiable(_stars);

  List<RecordItem> _histories = <RecordItem>[];
  List<RecordItem> get histories => List.unmodifiable(_histories);

  /// 应用启动：初始化数据库 + 载入全部数据
  Future<void> bootstrap() async {
    // 1.55.0 起**不再内置视频源**：`assets/data/init_site.json` 已删除，
    // site 库不再做「空库时种一批默认源」这一步 —— 全新安装、重置软件、
    // 手动删空都是真正的空源，由用户自己导入配置或手动添加接口。
    // 附带修掉的老问题：以前把源删光后重启，内置源又会被种回来。
    await ZyDatabase.instance.initDb(
      DbNames.setting,
      defaults: _defaultSettingData,
    );
    await refresh();
    _ready = true;
    notifyListeners();
  }

  Future<void> refresh() async {
    await Future.wait([loadSites(), loadSetting(), loadStars(), loadHistories()]);
    notifyListeners();
  }

  /// 重新从存储加载全部数据并刷新内存（备份恢复后调用）。
  Future<void> reloadAll() async {
    await Future.wait([loadSites(), loadSetting(), loadStars(), loadHistories()]);
    notifyListeners();
  }

  // --------------------------------------------------------------------------
  // 默认数据（来自 assets）
  //
  // 只有「默认设置」还有内置数据；视频源从 1.55.0 起不再预置。
  // --------------------------------------------------------------------------

  Future<List<Map<String, dynamic>>> _defaultSettingData() async {
    final raw = await rootBundle.loadString(AppConstants.defaultSettingAsset);
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return <Map<String, dynamic>>[
      {'id': 0, 'key': 'config'},
    ];
  }

  // --------------------------------------------------------------------------
  // 视频源
  // --------------------------------------------------------------------------

  Future<void> loadSites() async {
    final list = await ZyDatabase.instance.getAll(DbNames.site);
    // 同一个 key 在库里出现多次是脏数据（并发写 keys 列表没有互斥），
    // 它们的启停/删除都按 key 操作、根本区分不开，这里只留第一条 ——
    // 否则列表里会出现两条一模一样的源，重排/删除时还会互相打架。
    final seen = <String>{};
    final sites = <Site>[];
    for (final json in list) {
      final site = Site.fromJson(json);
      if (site.key.isEmpty) continue;
      if (!seen.add(site.key)) continue;
      sites.add(site);
    }
    _sites = sites;
    notifyListeners();
  }

  Site? siteOf(String key) {
    for (final s in _sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  /// 把收藏 / 历史记录的 `{siteKey}-{videoId}` 拆成 (siteKey, videoId)。
  ///
  /// ⚠️ 站点 key 是 **UUID**（自带 4 个连字符），按第一个连字符切会切出一个不存在的
  /// 站点 —— 收藏页点进去就报「获取详情失败」。
  /// 这里从右往左找**第一个能在源列表里匹配上**的前缀，
  /// 即使 videoId 里含连字符也能正确拆开；都匹配不上时退回按最后一个连字符切。
  List<String> resolveRecordKey(String key) {
    const dash = 0x2D; // '-'
    for (var i = key.length - 1; i > 0; i--) {
      if (key.codeUnitAt(i) != dash) continue;
      final siteKey = key.substring(0, i);
      if (siteOf(siteKey) != null) return [siteKey, key.substring(i + 1)];
    }
    return RecordItem.splitKey(key);
  }

  /// 启用 / 停用某个源
  ///
  /// 用 `put`（upsert）而不是以前的 remove + add：后者在两次 `await` 之间
  /// 是「库里已没有这条、keys 列表还没写回」的中间态，连点开关或与检测收尾
  /// 撞车时会互相覆盖 keys 列表，条目就这么丢了。状态本来就一致时直接跳过。
  Future<void> toggleSite(Site site, bool value) async {
    if (site.isActive == value) return;
    await ZyDatabase.instance.put(
      DbNames.site,
      site.copyWith(isActive: value).toJson(),
    );
    await loadSites();
  }

  /// 置顶某个源（只调整顺序，不动条目）
  Future<void> pinSite(Site site) async {
    final keys = _sites.map((s) => s.key).toList();
    final index = keys.indexOf(site.key);
    if (index <= 0) return;
    keys.removeAt(index);
    keys.insert(0, site.key);
    await ZyDatabase.instance.reorder(DbNames.site, keys);
    await loadSites();
  }

  /// 批量启停源（源可用性检测后自动停用失效源用）。
  ///
  /// 用 `put`（upsert）逐条写，比 [toggleSite] 的 remove + add 少一半 IO；
  /// 状态本来就一致的条目直接跳过。
  Future<void> setSitesActive(Iterable<Site> targets, bool active) async {
    var changed = false;
    for (final s in targets) {
      if (s.isActive == active) continue;
      await ZyDatabase.instance.put(
        DbNames.site,
        s.copyWith(isActive: active).toJson(),
      );
      changed = true;
    }
    if (changed) await loadSites();
  }

  /// 按给定顺序重写源库（只调顺序，不改启用状态）。
  /// 「检测全部」结束后把可用源排前、不可用排后用。
  ///
  /// ⚠️ 只写 key 列表顺序，**绝不 removeAll + 逐条 add**：那条路在
  /// `add` 遇到重复 key 时静默丢条目，是「检测完源少了几条」的元凶。
  Future<void> reorderSites(List<Site> ordered) async {
    await ZyDatabase.instance.reorder(
      DbNames.site,
      ordered.map((s) => s.key).toList(),
    );
    await loadSites();
  }

  /// 批量删除源（源管理页「清除死站」「清空所有源」用），返回实际删除数量。
  ///
  /// 走 [ZyDatabase.removeMany]，key 列表只重写一次；剩下的源保持原有顺序
  /// （含置顶）。[onProgress] 回报（已删, 总数），供界面显示进度 ——
  /// 逐条删会在 Windows 端同步写盘，没有进度提示时看着就像卡死。
  Future<int> removeSites(
    Iterable<Site> targets, {
    void Function(int done, int total)? onProgress,
  }) async {
    final removed = await ZyDatabase.instance.removeMany(
      DbNames.site,
      targets.map((s) => s.key),
      onProgress: onProgress,
    );
    if (removed > 0) await loadSites();
    return removed;
  }

  /// 导入视频源（配置地址），与现有源**合并**（按 key 更新/追加，不清空已有源）。
  ///
  /// 区别于早期的「覆盖」导入：同名 key 的源被新数据更新，其余追加到现有源之后；
  /// 需要插件的 spider 源在 [SourceImport.parse] 中已被跳过。
  ///
  /// 返回导入摘要（新增 / 更新 / 跳过数量、识别到的格式、失败原因），
  /// 供源管理页给出准确反馈。
  Future<ImportSummary> importSites(String url) async {
    final parsed = await HttpService.instance.importSites(url);
    if (parsed.sites.isEmpty) return parsed;

    var added = 0;
    var updated = 0;
    for (final site in parsed.sites) {
      final existed =
          await ZyDatabase.instance.containsKey(DbNames.site, site.key);
      await ZyDatabase.instance.put(DbNames.site, site.toJson());
      if (existed) {
        updated++;
      } else {
        added++;
      }
    }
    await loadSites();
    return ImportSummary(
      sites: parsed.sites,
      skipped: parsed.skipped,
      format: parsed.format,
      message: parsed.message,
      added: added,
      updated: updated,
    );
  }

  /// 从 TVBox / ZYFun 的 JSON 文本导入视频源（合并导入，保留现有源）。
  ///
  /// 同名 key 的源会被更新，其余追加；需要插件的 spider 源自动跳过。
  /// 返回导入结果摘要（新增 / 更新 / 跳过数量、识别到的格式）。
  ///
  /// [onProgress] 回报（已写, 总数）。Windows 端每次 `put` 都要把整份偏好
  /// 序列化后同步写盘，几十条连着写会把 UI 线程按住几秒 —— 界面上必须能
  /// 看到数字在走，否则用户只会以为「点了没反应」。
  Future<ImportSummary> importSitesFromContent(
    String content, {
    void Function(int done, int total)? onProgress,
  }) async {
    final parsed = SourceImport.parse(content);
    if (parsed.sites.isEmpty) return parsed; // 携带 message 说明失败原因
    var added = 0;
    var updated = 0;
    final total = parsed.sites.length;
    onProgress?.call(0, total);
    var done = 0;
    for (final site in parsed.sites) {
      final existed =
          await ZyDatabase.instance.containsKey(DbNames.site, site.key);
      await ZyDatabase.instance.put(DbNames.site, site.toJson());
      if (existed) {
        updated++;
      } else {
        added++;
      }
      done++;
      onProgress?.call(done, total);
      // 让出事件循环给进度条刷新：12 条以内每条都让，再多按 12 条一让，
      // 避免一条一个 microtask 把整批导入拖太久。
      if (done % 12 == 0 || done == total) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    }
    await loadSites();
    return ImportSummary(
      sites: parsed.sites,
      skipped: parsed.skipped,
      format: parsed.format,
      added: added,
      updated: updated,
    );
  }

  // --------------------------------------------------------------------------
  // 配置
  // --------------------------------------------------------------------------

  /// 保存单个源（手动添加 / 编辑接口用），key 相同则覆盖。
  ///
  /// 返回 true 表示这是**新增**，false 表示更新了已有条目 —— 界面据此提示
  /// 「已添加」还是「已更新」。
  ///
  /// 走 `put`（upsert）而不是 remove + add：key 是收藏与播放记录的关联标识，
  /// 中间态一旦被别的写操作撞上就会丢记录。
  Future<bool> saveSite(Site site) async {
    final existed =
        await ZyDatabase.instance.containsKey(DbNames.site, site.key);
    await ZyDatabase.instance.put(DbNames.site, site.toJson());
    await loadSites();
    return !existed;
  }

  Future<void> loadSetting() async {
    final data = await ZyDatabase.instance.get(DbNames.setting, 'config');
    _config = data == null ? const AppConfig() : AppConfig.fromJson(data);
    // 把「强制软件解码」同步到原生静态开关（Android 专用，其他平台内部直接 return）。
    // 应用启动 / 恢复备份后都会走到这里，保证原生侧与持久化配置一致。
    await SystemControl.setForceSoftwareDecode(_config.forceSoftwareDecode);
    notifyListeners();
  }

  /// 记住播放页选择的画面比例
  Future<void> setPlayerAspect(String key) async {
    if (_config.playerAspect == key) return;
    _config = _config.copyWith(playerAspect: key);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 记住自定义画面比例（形如 `21:9`；空串表示未设置）
  Future<void> setPlayerCustomAspect(String value) async {
    if (_config.playerCustomAspect == value) return;
    _config = _config.copyWith(playerCustomAspect: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 记住播放页选择的画面大小
  Future<void> setPlayerScale(String key) async {
    if (_config.playerScale == key) return;
    _config = _config.copyWith(playerScale: key);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 手动交换画面宽高（纠正「竖屏视频被当成横屏」的源）
  Future<void> setPlayerFlip(bool value) async {
    if (_config.playerFlip == value) return;
    _config = _config.copyWith(playerFlip: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 全屏播放时是否在右上角显示实时下载速度
  Future<void> setShowSpeed(bool value) async {
    if (_config.showSpeed == value) return;
    _config = _config.copyWith(showSpeed: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 强制使用软件解码器（仅 Android 生效）。下次播放生效。
  Future<void> setForceSoftwareDecode(bool value) async {
    if (_config.forceSoftwareDecode == value) return;
    _config = _config.copyWith(forceSoftwareDecode: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    await SystemControl.setForceSoftwareDecode(value);
    notifyListeners();
  }

  /// 卡片显示模式：竖向 / 横向 / 瀑布流三选一，默认竖向。
  /// 三种互斥，切换即时生效（网格组件监听 config 重建）。
  Future<void> setViewMode(ViewMode mode) async {
    if (_config.viewMode == mode) return;
    _config = _config.copyWith(viewMode: mode);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 首页顶栏是否显示「视图切换」按钮，默认关闭（顶栏更简洁）
  Future<void> setShowViewToggle(bool value) async {
    if (_config.showViewToggle == value) return;
    _config = _config.copyWith(showViewToggle: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 收藏与历史是否合并成一个页面（顶部两栏），默认分开。
  /// 改完立刻生效：导航栏项数会跟着变（MainPage 监听 config 重建）。
  Future<void> setMergeRecords(bool value) async {
    if (_config.mergeRecords == value) return;
    _config = _config.copyWith(mergeRecords: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 全屏长按加速倍率（2.0 / 4.0 / 8.0），默认 2.0
  Future<void> setPlayerLongPressRate(double value) async {
    if (_config.playerLongPressRate == value) return;
    _config = _config.copyWith(playerLongPressRate: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 显示模式：'system' / 'light' / 'dark'
  Future<void> setThemeMode(String value) async {
    final next = value == 'light' || value == 'dark' ? value : 'system';
    if (_config.themeMode == next) return;
    _config = _config.copyWith(themeMode: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 自定义播放器的可执行文件路径（Windows 专属）。
  /// 空字符串表示未设置，外部播放回退到自动查找已安装的播放器。
  Future<void> setExternalPlayerPath(String path) async {
    final next = path.trim();
    if (_config.externalPlayerPath == next) return;
    _config = _config.copyWith(externalPlayerPath: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 指定 Android 外部播放器：package 为空表示回到「系统分享」。
  /// label 只用于设置页显示，卸载后仍能看出之前选了哪个应用。
  Future<void> setExternalPlayer(String package, String label) async {
    final nextPackage = package.trim();
    final nextLabel = label.trim();
    if (_config.externalPlayerPackage == nextPackage &&
        _config.externalPlayerLabel == nextLabel) {
      return;
    }
    _config = _config.copyWith(
      externalPlayerPackage: nextPackage,
      externalPlayerLabel: nextLabel,
    );
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 详情页绿色播放按钮改走外部播放器（true）还是内置播放页（false）。
  /// 切换后立即落盘，下次进任何详情页都按这个来。
  Future<void> setDetailPlayExternal(bool value) async {
    if (_config.detailPlayExternal == value) return;
    _config = _config.copyWith(detailPlayExternal: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 左上角性能浮层开关（设置 → 关于 → 「版本更新」长按）。
  /// 采样器由浮层自己启停，这里只负责持久化与通知。
  Future<void> setShowPerfHud(bool value) async {
    if (_config.showPerfHud == value) return;
    _config = _config.copyWith(showPerfHud: value);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 字幕字号档位（0 小 / 1 标准 / 2 大 / 3 特大）。
  Future<void> setSubtitleSize(int size) async {
    final next = size.clamp(0, 3);
    if (_config.subtitleSize == next) return;
    _config = _config.copyWith(subtitleSize: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 在线字幕默认来源：'xunlei' / 'opensubtitles'
  Future<void> setSubtitleSource(String source) async {
    final next = source == 'opensubtitles' ? source : 'xunlei';
    if (_config.subtitleSource == next) return;
    _config = _config.copyWith(subtitleSource: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 在线字幕默认语言（空串 = 不限）
  Future<void> setSubtitleLanguage(String language) async {
    final next = language.trim().toLowerCase();
    if (_config.subtitleLanguage == next) return;
    _config = _config.copyWith(subtitleLanguage: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  /// 设置版本更新清单地址（留空则回到内置默认地址）。
  Future<void> setUpdateUrl(String url) async {
    final next = url.trim();
    if (_config.updateUrl == next) return;
    _config = _config.copyWith(updateUrl: next);
    await ZyDatabase.instance.put(DbNames.setting, _config.toJson());
    notifyListeners();
  }

  // --------------------------------------------------------------------------
  // 收藏
  // --------------------------------------------------------------------------

  Future<void> loadStars() async {
    final list = await ZyDatabase.instance.getAll(DbNames.star);
    _stars = list.map(RecordItem.fromJson).toList()
      // 收藏分栏「最新收藏在前」：按写入时间倒序；无 ts 的老数据排在末尾
      ..sort((a, b) => b.ts.compareTo(a.ts));
    notifyListeners();
  }

  bool isStarred(String key) => _stars.any((s) => s.key == key);

  Future<bool> addStar(RecordItem item) async {
    // 兜底写入时间：旧调用方未传 ts（0）时自动补当前时间，保证倒序正确
    final record = item.ts == 0
        ? item.copyWithRecord(ts: DateTime.now().millisecondsSinceEpoch)
        : item;

    // 乐观更新：先把内存和图标切过去，再异步写盘。
    // 以前是 await put + await loadStars（整库重读）之后才 notifyListeners，
    // 按钮要等两次磁盘 IO 才变红，Windows 上每次写盘都是整份序列化，尤其明显。
    final had = _stars.any((s) => s.key == record.key);
    final previous = had
        ? _stars.firstWhere((s) => s.key == record.key)
        : null;
    _stars.removeWhere((s) => s.key == record.key);
    _stars.add(record);
    _sortStars();
    notifyListeners();

    // 用 put（upsert）而非 add：即使出现「内存状态短暂过期」导致重复收藏，
    // 也不会因为 key 已存在而静默返回 false，保证收藏一定成功落库。
    final ok = await ZyDatabase.instance.put(DbNames.star, record.toJson());
    if (!ok) {
      // 落库失败就把界面切回原样，别让用户以为收藏成功了
      _stars.removeWhere((s) => s.key == record.key);
      if (previous != null) _stars.add(previous);
      _sortStars();
      notifyListeners();
    }
    return ok;
  }

  Future<bool> removeStar(String key) async {
    final index = _stars.indexWhere((s) => s.key == key);
    if (index < 0) {
      // 内存里没有（极少见，比如刚启动尚未 loadStars）：走老路径兜底
      final ok = await ZyDatabase.instance.remove(DbNames.star, key);
      await loadStars();
      return ok;
    }
    final previous = _stars[index];
    _stars.removeAt(index);
    notifyListeners();

    final ok = await ZyDatabase.instance.remove(DbNames.star, key);
    if (!ok) {
      _stars.add(previous);
      _sortStars();
      notifyListeners();
    }
    return ok;
  }

  void _sortStars() {
    _stars.sort((a, b) => b.ts.compareTo(a.ts));
  }

  /// 收藏 / 取消收藏
  Future<bool> toggleStar(RecordItem item) async {
    if (isStarred(item.key)) {
      return removeStar(item.key);
    }
    return addStar(item);
  }

  Future<bool> clearStars() async {
    final ok = await ZyDatabase.instance.removeAll(DbNames.star);
    await loadStars();
    return ok;
  }

  // --------------------------------------------------------------------------
  // 播放记录
  // --------------------------------------------------------------------------

  Future<void> loadHistories() async {
    final list = await ZyDatabase.instance.getAll(DbNames.history);
    _histories = list.map(RecordItem.fromJson).toList()
      // 历史分栏「最近观看在前」：按最近更新时间倒序；无 ts 的老数据排在末尾
      ..sort((a, b) => b.ts.compareTo(a.ts));
    notifyListeners();
  }

  RecordItem? historyOf(String key) {
    for (final h in _histories) {
      if (h.key == key) return h;
    }
    return null;
  }

  Future<bool> addHistory(RecordItem item) async {
    // 兜底写入时间：旧调用方未传 ts（0）时自动补当前时间，保证倒序正确
    final record = item.ts == 0
        ? item.copyWithRecord(ts: DateTime.now().millisecondsSinceEpoch)
        : item;
    final ok = await ZyDatabase.instance.add(DbNames.history, record.toJson());
    await loadHistories();
    return ok;
  }

  /// 更新播放进度（播放页每 10 秒写一次）。
  /// 刷新时间戳，使「最近观看」的影片排到历史分栏最前。
  Future<void> updateHistory(RecordItem item) async {
    final record = item.copyWithRecord(ts: DateTime.now().millisecondsSinceEpoch);
    await ZyDatabase.instance.update(DbNames.history, record.toJson());
    final index = _histories.indexWhere((h) => h.key == item.key);
    if (index >= 0) {
      _histories[index] = record;
      // 内存里直接重排，返回历史分栏时不用等下次 load 就能看到置顶效果
      _histories.sort((a, b) => b.ts.compareTo(a.ts));
      notifyListeners();
    }
  }

  /// 开始播放某影片：确保历史中存在该条，并把 ts 刷新为「现在」使其置顶。
  ///
  /// 解决「重播同一部影片却没回到历史最前」的 bug：
  /// 详情页原先在 key 已存在时直接 return、播放页写进度也只更新 currentTime/duration
  /// 不碰 ts，导致重播的影片 ts 停留在最初那次。这里统一在「开始播放」时刷新 ts。
  /// - 从未播放过 → 新建（ts=now）。
  /// - 已存在（重播）→ 保留原播放进度，仅刷新 ts 置顶，并用最新详情更新元信息。
  Future<void> touchHistory(RecordItem item) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final index = _histories.indexWhere((h) => h.key == item.key);
    final RecordItem record;
    if (index >= 0) {
      // 重播：保留原进度，只刷新 ts 置顶
      final old = _histories[index];
      record = item.copyWithRecord(
        ts: now,
        currentTime: old.currentTime,
        duration: old.duration,
      );
    } else {
      record = item.copyWithRecord(ts: now);
    }
    await ZyDatabase.instance.put(DbNames.history, record.toJson());
    if (index >= 0) {
      _histories[index] = record;
    } else {
      _histories.add(record);
    }
    _histories.sort((a, b) => b.ts.compareTo(a.ts));
    notifyListeners();
  }

  Future<bool> clearHistories() async {
    final ok = await ZyDatabase.instance.removeAll(DbNames.history);
    await loadHistories();
    return ok;
  }

  /// 删除单条播放记录（收藏页历史分栏的卡片删除用）
  Future<bool> removeHistory(String key) async {
    final ok = await ZyDatabase.instance.remove(DbNames.history, key);
    await loadHistories();
    return ok;
  }

  // --------------------------------------------------------------------------
  // 搜索历史
  // --------------------------------------------------------------------------

  static const String _searchHistoryKey = 'history';

  /// 读取搜索历史（最近搜索在前）
  Future<List<String>> getSearchHistory() async {
    final item =
        await ZyDatabase.instance.get(DbNames.search, _searchHistoryKey);
    if (item == null) return <String>[];
    final words = item['words'];
    if (words is List) {
      return words.map((e) => e.toString()).toList();
    }
    return <String>[];
  }

  /// 新增一条搜索历史：去重并置顶，最多保留 30 条
  Future<void> addSearchKeyword(String word) async {
    final w = word.trim();
    if (w.isEmpty) return;
    final list = await getSearchHistory();
    list.remove(w);
    list.insert(0, w);
    if (list.length > 30) list.removeRange(30, list.length);
    await ZyDatabase.instance.put(DbNames.search, {
      'key': _searchHistoryKey,
      'words': list,
    });
    notifyListeners();
  }

  /// 删除单条搜索历史
  Future<void> removeSearchKeyword(String word) async {
    final list = await getSearchHistory();
    if (!list.remove(word)) return;
    await ZyDatabase.instance.put(DbNames.search, {
      'key': _searchHistoryKey,
      'words': list,
    });
    notifyListeners();
  }

  /// 清空全部搜索历史
  Future<void> clearSearchHistory() async {
    await ZyDatabase.instance.removeAll(DbNames.search);
    notifyListeners();
  }

  // --------------------------------------------------------------------------
  // 局域网设备同步
  // --------------------------------------------------------------------------

  /// 导出指定库（site / setting / star / history 等）的原始数据，用于局域网同步。
  /// 直接读取存储层 JSON，不关心具体模型字段，保证两端格式一致。
  Future<Map<String, List<Map<String, dynamic>>>> exportDbs(
    Iterable<String> dbs,
  ) async {
    final result = <String, List<Map<String, dynamic>>>{};
    for (final db in dbs) {
      result[db] = await ZyDatabase.instance.getAll(db);
    }
    return result;
  }

  /// 把远端拉取的数据合并进本地（按 key upsert）。
  ///
  /// 返回各库**实际发生变化**（新增或内容不同）的条数 —— 反复同步同一份数据
  /// 时全是 0，因为没有任何写入。
  ///
  /// [onProgress] 在写库过程中回报进度（库名、已写、总数），用于界面显示
  /// 「正在写入 320/1200」。
  Future<Map<String, int>> importDbs(
    Map<String, List<Map<String, dynamic>>> data, {
    void Function(String db, int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final summary = <String, int>{};
    for (final entry in data.entries) {
      if (isCancelled?.call() ?? false) break;
      final written = await ZyDatabase.instance.importRaw(
        entry.key,
        entry.value,
        onProgress: (done, total) => onProgress?.call(entry.key, done, total),
        isCancelled: isCancelled,
      );
      summary[entry.key] = written;
    }
    // 同步完后统一刷新内存，让收藏 / 历史 / 源 / 配置实时生效
    await reloadAll();
    return summary;
  }

  // --------------------------------------------------------------------------
  // 重置
  // --------------------------------------------------------------------------

  /// 重置软件：清空全部数据，恢复默认设置（视频源清空，不再种内置源）
  Future<void> resetApp() async {
    await ZyDatabase.instance.clearDB();
    await ZyDatabase.instance.reset(DbNames.setting, defaults: _defaultSettingData);
    await refresh();
  }
}
