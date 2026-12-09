/// 视频条目。
///
/// xml 源里对应 <video> 节点，json 源里对应 list 中的 vod_* 字段，
/// 两者统一映射成本类后再交给 UI 使用。
class Video {
  final String id;
  final String tid;
  final String name;
  final String type;
  final String pic;
  final String lang;
  final String area;
  final String year;
  final String note;
  final String actor;
  final String director;
  final String des;
  final String last;

  const Video({
    this.id = '',
    this.tid = '',
    this.name = '',
    this.type = '',
    this.pic = '',
    this.lang = '',
    this.area = '',
    this.year = '',
    this.note = '',
    this.actor = '',
    this.director = '',
    this.des = '',
    this.last = '',
  });

  factory Video.fromJson(Map<dynamic, dynamic> json) {
    return Video(
      id: _s(json['id']),
      tid: _s(json['tid']),
      name: _s(json['name']),
      type: _s(json['type']),
      pic: _s(json['pic']),
      lang: _s(json['lang']),
      area: _s(json['area']),
      year: _s(json['year']),
      note: _s(json['note']),
      actor: _s(json['actor']),
      director: _s(json['director']),
      des: _s(json['des']),
      last: _s(json['last']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'tid': tid,
        'name': name,
        'type': type,
        'pic': pic,
        'lang': lang,
        'area': area,
        'year': year,
        'note': note,
        'actor': actor,
        'director': director,
        'des': des,
        'last': last,
      };

  Video copyWith({
    String? id,
    String? tid,
    String? name,
    String? type,
    String? pic,
    String? lang,
    String? area,
    String? year,
    String? note,
    String? actor,
    String? director,
    String? des,
    String? last,
  }) {
    return Video(
      id: id ?? this.id,
      tid: tid ?? this.tid,
      name: name ?? this.name,
      type: type ?? this.type,
      pic: pic ?? this.pic,
      lang: lang ?? this.lang,
      area: area ?? this.area,
      year: year ?? this.year,
      note: note ?? this.note,
      actor: actor ?? this.actor,
      director: director ?? this.director,
      des: des ?? this.des,
      last: last ?? this.last,
    );
  }

  static String _s(dynamic v) => v == null ? '' : v.toString();
}

/// 一条播放线路。
///
/// maccms 的 `vod_play_from`（线路名）和 `vod_play_url`（选集）都是 `$$$` 分隔的
/// 多段，两边同一序号一一对应。只采一家的站通常只有一段，但聚合站会把同一部片的
/// 多个站点片源都塞进来（实测某站 11 条：「金鹰」「闪电」「量子」「红牛」…），
/// 各线路的集数、清晰度、可用性都可能不同 —— 金鹰只有 19 集、量子有 21 集。
class PlayLine {
  /// 线路名（`vod_play_from` 的对应项）。为空时由解析层补成「线路N」。
  final String name;

  /// 该线路的原始选集，每项形如 `第1集$https://…/index.m3u8`。
  final List<String> items;

  const PlayLine(this.name, this.items);

  int get length => items.length;
}

/// 视频详情 = 视频条目 + 播放线路（[PlayLine.items] 每项原始写法为「集名$地址」）
class VideoDetail extends Video {
  /// 全部线路，按源站给出的顺序（第一条即原先只认的那条）
  final List<PlayLine> lines;

  const VideoDetail({
    super.id,
    super.tid,
    super.name,
    super.type,
    super.pic,
    super.lang,
    super.area,
    super.year,
    super.note,
    super.actor,
    super.director,
    super.des,
    super.last,
    this.lines = const [],
  });

  /// 第一条线路的选集。大多数调用只关心「默认线路有哪些集」，
  /// 多线路的切换由 [lines] 决定。
  List<String> get m3u8List =>
      lines.isEmpty ? const <String>[] : lines.first.items;

  /// [m3u8List] 是单线路的旧写法，[lines] 优先；两者都没有则为空。
  factory VideoDetail.fromVideo(
    Video v, {
    List<String> m3u8List = const [],
    List<PlayLine> lines = const [],
  }) {
    final resolved = lines.isNotEmpty
        ? lines
        : (m3u8List.isEmpty ? const <PlayLine>[] : [PlayLine('', m3u8List)]);
    return VideoDetail(
      id: v.id,
      tid: v.tid,
      name: v.name,
      type: v.type,
      pic: v.pic,
      lang: v.lang,
      area: v.area,
      year: v.year,
      note: v.note,
      actor: v.actor,
      director: v.director,
      des: v.des,
      last: v.last,
      lines: resolved,
    );
  }

  factory VideoDetail.fromJson(Map<dynamic, dynamic> json) {
    final rawLines = json['lines'];
    if (rawLines is List && rawLines.isNotEmpty) {
      final lines = <PlayLine>[];
      for (final item in rawLines) {
        if (item is! Map) continue;
        final items = item['items'];
        lines.add(PlayLine(
          item['name']?.toString() ?? '',
          items is List ? items.map((e) => e.toString()).toList() : const [],
        ));
      }
      if (lines.isNotEmpty) {
        return VideoDetail.fromVideo(Video.fromJson(json), lines: lines);
      }
    }
    final list = json['m3u8List'];
    return VideoDetail.fromVideo(
      Video.fromJson(json),
      m3u8List: list is List ? list.map((e) => e.toString()).toList() : const [],
    );
  }

  @override
  Map<String, dynamic> toJson() {
    final json = super.toJson();
    json['m3u8List'] = m3u8List;
    json['lines'] = [
      for (final line in lines) {'name': line.name, 'items': line.items},
    ];
    return json;
  }
}

/// 一集可播放项：value 为真实播放地址，label 为选集标签
class PlayItem {
  final String index;
  final String value;
  final String label;
  final String siteKey;
  final String videoId;

  const PlayItem({
    required this.index,
    required this.value,
    required this.label,
    required this.siteKey,
    required this.videoId,
  });

  static final RegExp _plainIndexRe = RegExp(r'^第?\s*\d+\s*[集期话回篇]?$');
  static final RegExp _bareNumberRe = RegExp(r'^\d+$');

  /// 只表达序号的标签（`1` / `01` / `第1集` / `第12期`）。
  ///
  /// 这类标签在紧凑的序号方块里显示数字比显示文字更整齐，一行能多放几集。
  /// 纯数字的日期（`20261021`）虽然也是数字，但位数远超剧集序号，要排除。
  bool get isPlainIndex {
    final s = label.trim();
    if (s.runes.length > 5) return false; // 「第100集」5 字以内；日期 6~8 字
    return _plainIndexRe.hasMatch(s);
  }

  /// 从源站给的集名生成选集标签。
  ///
  /// 大多数剧集源站给的就是「第01集」，直接用没问题。但**综艺 / 番外**常见的
  /// 是日期或别的名字 —— 实测某些大陆综艺的原始集名是
  /// `超前速递` / `第1期上` / `261021偏爱日记` / `加更` / `第2期上`。
  ///
  /// 早期实现一律按序号重生成「第 N 集」，这些信息全被抹掉：用户看不出哪天播的，
  /// 也分不清正片、花絮和加更，几十集看起来一模一样。
  ///
  /// [rawName] 源站集名；[position] 第几项（1 起），仅在没有可用集名时兜底。
  static String labelFrom(String rawName, int position) {
    final name = rawName.trim();
    if (name.isEmpty) return '第$position集';
    // 短的裸数字（`1` / `01`）没有语境，用序号更清楚；但 5 位以上的纯数字
    // 多半是日期（`20261021` / `261021`），剧集序号不可能到这个位数，要留着。
    if (_bareNumberRe.hasMatch(name) && name.length <= 4) return '第$position集';
    return name;
  }
}

/// 收藏 / 历史记录条目：视频信息 + 播放位置
class RecordItem extends Video {
  /// `${siteKey}-${videoId}`，与 uni-app 版保持一致
  final String key;
  /// 最近一次播放的集名
  final String label;
  /// 最近一次播放的地址
  final String url;
  final double currentTime;
  final double duration;
  /// 写入/最近一次更新时间（epoch 毫秒），用于收藏/历史分栏「最新在前」倒序。
  /// 旧数据没有此字段时按 0 处理，自然排在列表末尾。
  final int ts;

  const RecordItem({
    required this.key,
    this.label = '',
    this.url = '',
    this.currentTime = 0,
    this.duration = 0,
    this.ts = 0,
    super.id,
    super.tid,
    super.name,
    super.type,
    super.pic,
    super.lang,
    super.area,
    super.year,
    super.note,
    super.actor,
    super.director,
    super.des,
    super.last,
  });

  factory RecordItem.fromJson(Map<dynamic, dynamic> json) {
    final v = Video.fromJson(json);
    return RecordItem(
      key: (json['key'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      currentTime: _d(json['currentTime']),
      duration: _d(json['duration']),
      ts: json['ts'] is int ? json['ts'] as int : int.tryParse('${json['ts']}') ?? 0,
      id: v.id,
      tid: v.tid,
      name: v.name,
      type: v.type,
      pic: v.pic,
      lang: v.lang,
      area: v.area,
      year: v.year,
      note: v.note,
      actor: v.actor,
      director: v.director,
      des: v.des,
      last: v.last,
    );
  }

  @override
  Map<String, dynamic> toJson() {
    final json = super.toJson();
    json.addAll({
      'key': key,
      'label': label,
      'url': url,
      'currentTime': currentTime,
      'duration': duration,
      'ts': ts,
    });
    return json;
  }

  /// 解析收藏/历史的 key，返回 (siteKey, videoId)。
  ///
  /// ⚠️ 内置源的 key 是 **UUID**（形如 `210d9548-8f89-410c-8ca3-d6b69c0a513c`），
  /// 本身就带 4 个连字符，所以**不能按第一个连字符切**：
  /// `split('-')[0]` 只会切出 `210d9548` 这种不存在的站点，详情页随即报
  /// 「获取详情失败」。这里按**最后一个**连字符切（videoId 是数字，不含连字符）。
  /// 更精确的拆法见 `AppState.resolveRecordKey()`。
  static List<String> splitKey(String key) {
    final idx = key.lastIndexOf('-');
    if (idx <= 0) return [key, ''];
    return [key.substring(0, idx), key.substring(idx + 1)];
  }

  RecordItem copyWithRecord({
    String? label,
    String? url,
    double? currentTime,
    double? duration,
    int? ts,
  }) {
    return RecordItem(
      key: key,
      label: label ?? this.label,
      url: url ?? this.url,
      currentTime: currentTime ?? this.currentTime,
      duration: duration ?? this.duration,
      ts: ts ?? this.ts,
      id: id,
      tid: tid,
      name: name,
      type: type,
      pic: pic,
      lang: lang,
      area: area,
      year: year,
      note: note,
      actor: actor,
      director: director,
      des: des,
      last: last,
    );
  }

  /// 播放进度百分比（0 ~ 100）
  int get progress {
    if (currentTime <= 0 || duration <= 0) return 0;
    final p = (100 * currentTime / duration).round();
    return p.clamp(0, 100);
  }

  static double _d(dynamic v) {
    if (v == null) return 0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0;
  }
}

/// 首页 / 搜索 / 收藏 / 历史的卡片显示模式 —— **三选一**，互斥。
///
/// 1.33.0 之前是「横版卡片」一个开关，1.35.0 又加了「瀑布流」变成两个独立
/// 布尔（靠优先级压：瀑布流 > 横版）。两个开关要用户自己理解先后关系，容易
/// 配出"两个都开着，到底哪个生效"的困惑，1.36.1 起合并成单一枚举。
enum ViewMode {
  /// 竖向海报（默认）：列数按宽度自适应，海报裁成统一竖版比例。
  portrait,

  /// 横向卡片：左图右文，手机竖屏每行一个，平板多列。
  landscape,

  /// 瀑布流：按海报**原始比例**排，不等高、不裁切。
  waterfall;

  /// 中文名（设置页、首页顶栏按钮、选择弹层共用）
  String get label => switch (this) {
        ViewMode.portrait => '竖向海报',
        ViewMode.landscape => '横向卡片',
        ViewMode.waterfall => '瀑布流',
      };

  /// 点一下顶栏按钮时切到的下一个模式：竖向 → 横向 → 瀑布流 → 竖向
  ViewMode get next => switch (this) {
        ViewMode.portrait => ViewMode.landscape,
        ViewMode.landscape => ViewMode.waterfall,
        ViewMode.waterfall => ViewMode.portrait,
      };

  /// 宽松解析：新值优先，读不到就按 1.36.0 及更早的两个布尔反推。
  /// 老用户升级后看到的效果与升级前一致，不会莫名其妙跳回竖版。
  static ViewMode parse(Map<dynamic, dynamic> json) {
    switch (json['viewMode']?.toString()) {
      case 'portrait':
        return ViewMode.portrait;
      case 'landscape':
        return ViewMode.landscape;
      case 'waterfall':
        return ViewMode.waterfall;
    }
    // 老存档没有 viewMode：按当年的优先级（瀑布流 > 横向 > 竖向）还原
    if (_truthy(json['waterfall'])) return ViewMode.waterfall;
    if (_truthy(json['landscapeCard'])) return ViewMode.landscape;
    return ViewMode.portrait;
  }

  static bool _truthy(Object? v) => v == true || v?.toString() == 'true';
}

/// 软件配置（对应 setting 库里 key = config 的记录）
class AppConfig {
  final int id;
  final String key;

  /// 播放页画面比例，见 `utils/player_options.dart` 的 PlayerAspects
  final String playerAspect;

  /// 自定义画面比例（如 `21:9`、`2.35:1`）。
  /// 仅当 [playerAspect] 为 `custom` 时使用，空串表示还没设置过。
  final String playerCustomAspect;

  /// 播放页画面大小 / 填充方式，见 PlayerScales
  final String playerScale;

  /// 手动纠正画面方向：交换宽高。
  /// 少数视频源上报的分辨率方向与实际画面不符（竖屏视频被当成横屏），
  /// 打开这个开关就把显示比例的宽高对调，用户改过之后会一直被记住。
  final bool playerFlip;

  /// 全屏播放时在右上角显示实时下载速度
  final bool showSpeed;

  /// 强制使用软件解码器播放（仅 Android 生效）。
  /// 部分机型的硬件解码器在 H.264 High Profile/1080p 上会抛
  /// `MediaCodecVideoRenderer error`，开启后始终走软件解码器（如
  /// c2.android.avc.decoder），兼容性最好，代价是略耗电。默认关闭。
  final bool forceSoftwareDecode;

  /// 全屏播放时长按画面加速的倍率（2.0 / 4.0 / 8.0），默认 2.0。
  /// 长按期间把播放速度提到该倍率，松手恢复到 1.0。
  final double playerLongPressRate;

  /// 显示模式：'system' 跟随系统 / 'light' 浅色 / 'dark' 深色，默认跟随系统。
  final String themeMode;

  /// 卡片显示模式：竖向 / 横向 / 瀑布流，见 [ViewMode]。
  /// 三种互斥，不再有「两个开关谁的优先级高」的问题。
  final ViewMode viewMode;

  /// 首页顶栏是否显示「视图切换」按钮（竖向 / 横向卡片一键互换）。
  /// 默认关闭：顶栏只留站点与搜索，界面更干净；关闭时仍可在设置页
  /// 的「显示模式」里切换。
  final bool showViewToggle;

  /// 收藏与历史记录是否合并成一个页面（顶部 TabBar 分两栏）。
  /// 默认 false：各自独立成页，导航栏是「首页 / 收藏 / 历史 / 设置」；
  /// 开启后导航栏缩回「首页 / 收藏与历史 / 设置」，点进去再分栏。
  /// （1.33.0 之前一直是合并形态，这个开关用来照顾习惯老布局的用户）
  final bool mergeRecords;

  /// 自定义播放器的可执行文件路径（Windows 专属）。
  /// 设置后，「外部播放」会直接启动该 exe 并带上播放地址，
  /// 而不是自动查找已安装的播放器（PotPlayer / VLC 等）。为空表示未设置。
  final String externalPlayerPath;

  /// 指定的外部播放器包名（Android 专属）。为空 = 系统分享，每次弹选择器；
  /// 非空时「外部播放」直接调起该应用，不再让用户选。
  final String externalPlayerPackage;

  /// 上面包名对应的应用名，仅用于设置页展示。应用卸载后仍能从设置里认出
  /// 之前选的是谁，方便重新选择。
  final String externalPlayerLabel;

  /// 详情页绿色播放按钮走哪条路：false = 内置播放页，true = 外部播放器。
  /// 由详情页收藏按钮左边的切换按钮控制，切换后一直记住。
  /// 不影响「外部播放」那个独立按钮，它始终走外部播放。
  final bool detailPlayExternal;

  /// 字幕字号档位：0 小 / 1 标准 / 2 大 / 3 特大。
  /// 播放页按画面短边的比例换算成实际字号，横竖屏、半屏、小窗都协调。
  final int subtitleSize;

  /// 在线字幕默认来源：'xunlei' / 'opensubtitles'。
  final String subtitleSource;

  /// 在线字幕默认语言（仅 OpenSubtitles 支持筛选），空串表示不限。
  final String subtitleLanguage;

  /// 版本更新清单地址（`update.json`）。
  /// 为空时用内置默认地址（`UpdateService.defaultManifestUrl`）。
  /// 直连 GitHub raw 不通时，可改成自己的服务器或 Gitee raw 地址。
  final String updateUrl;

  /// 左上角是否显示性能信息浮层（帧耗时 / 掉帧 / 本进程 CPU）。
  /// 默认关闭，入口在 设置 → 关于 → 「版本更新」长按，用于排查卡顿。
  final bool showPerfHud;

  const AppConfig({
    this.id = 0,
    this.key = 'config',
    this.playerAspect = 'auto',
    this.playerCustomAspect = '',
    this.playerScale = 'fit',
    this.playerFlip = false,
    this.showSpeed = false,
    this.forceSoftwareDecode = false,
    this.playerLongPressRate = 2.0,
    this.themeMode = 'system',
    this.viewMode = ViewMode.portrait,
    this.showViewToggle = false,
    this.mergeRecords = false,
    this.externalPlayerPath = '',
    this.externalPlayerPackage = '',
    this.externalPlayerLabel = '',
    this.detailPlayExternal = false,
    this.subtitleSize = 1,
    this.subtitleSource = 'xunlei',
    this.subtitleLanguage = 'chi',
    this.updateUrl = '',
    this.showPerfHud = false,
  });

  factory AppConfig.fromJson(Map<dynamic, dynamic> json) {
    final mode = (json['themeMode'] ?? 'system').toString();
    return AppConfig(
      id: json['id'] is int ? json['id'] as int : int.tryParse('${json['id']}') ?? 0,
      key: (json['key'] ?? 'config').toString(),
      playerAspect: (json['playerAspect'] ?? 'auto').toString(),
      playerCustomAspect: (json['playerCustomAspect'] ?? '').toString(),
      playerScale: (json['playerScale'] ?? 'fit').toString(),
      playerFlip: json['playerFlip'] == true || json['playerFlip'].toString() == 'true',
      showSpeed: json['showSpeed'] == true || json['showSpeed'].toString() == 'true',
      forceSoftwareDecode: json['forceSoftwareDecode'] == true ||
          json['forceSoftwareDecode'].toString() == 'true',
      playerLongPressRate: () {
        final rate = json['playerLongPressRate'];
        if (rate == null) return 2.0;
        return rate is num ? rate.toDouble() : double.tryParse('$rate') ?? 2.0;
      }(),
      themeMode: mode == 'light' || mode == 'dark' ? mode : 'system',
      viewMode: ViewMode.parse(json),
      showViewToggle:
          json['showViewToggle'] == true || json['showViewToggle'].toString() == 'true',
      mergeRecords:
          json['mergeRecords'] == true || json['mergeRecords'].toString() == 'true',
      externalPlayerPath: (json['externalPlayerPath'] ?? '').toString(),
      externalPlayerPackage: (json['externalPlayerPackage'] ?? '').toString(),
      externalPlayerLabel: (json['externalPlayerLabel'] ?? '').toString(),
      detailPlayExternal: json['detailPlayExternal'] == true ||
          json['detailPlayExternal'].toString() == 'true',
      subtitleSize: () {
        final size = json['subtitleSize'];
        final value = size is num ? size.toInt() : int.tryParse('$size') ?? 1;
        return value.clamp(0, 3);
      }(),
      subtitleSource: () {
        final source = (json['subtitleSource'] ?? 'xunlei').toString();
        return source == 'opensubtitles' ? source : 'xunlei';
      }(),
      subtitleLanguage: (json['subtitleLanguage'] ?? 'chi').toString(),
      updateUrl: (json['updateUrl'] ?? '').toString(),
      showPerfHud:
          json['showPerfHud'] == true || json['showPerfHud'].toString() == 'true',
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'key': key,
        'playerAspect': playerAspect,
        'playerCustomAspect': playerCustomAspect,
        'playerScale': playerScale,
        'playerFlip': playerFlip,
        'showSpeed': showSpeed,
        'forceSoftwareDecode': forceSoftwareDecode,
        'playerLongPressRate': playerLongPressRate,
        'themeMode': themeMode,
        'viewMode': viewMode.name,
        // 两个旧布尔仍写出去：1.36.0 及更早的版本恢复本备份时还能读懂
        // （它们只认 landscapeCard / waterfall），不至于把显示模式丢掉。
        'landscapeCard': viewMode == ViewMode.landscape,
        'waterfall': viewMode == ViewMode.waterfall,
        'showViewToggle': showViewToggle,
        'mergeRecords': mergeRecords,
        'externalPlayerPath': externalPlayerPath,
        'externalPlayerPackage': externalPlayerPackage,
        'externalPlayerLabel': externalPlayerLabel,
        'detailPlayExternal': detailPlayExternal,
        'subtitleSize': subtitleSize,
        'subtitleSource': subtitleSource,
        'subtitleLanguage': subtitleLanguage,
        'updateUrl': updateUrl,
        'showPerfHud': showPerfHud,
      };

  AppConfig copyWith({
    String? playerAspect,
    String? playerCustomAspect,
    String? playerScale,
    bool? playerFlip,
    bool? showSpeed,
    bool? forceSoftwareDecode,
    double? playerLongPressRate,
    String? themeMode,
    ViewMode? viewMode,
    bool? showViewToggle,
    bool? mergeRecords,
    String? externalPlayerPath,
    String? externalPlayerPackage,
    String? externalPlayerLabel,
    bool? detailPlayExternal,
    int? subtitleSize,
    String? subtitleSource,
    String? subtitleLanguage,
    String? updateUrl,
    bool? showPerfHud,
  }) =>
      AppConfig(
        id: id,
        key: key,
        playerAspect: playerAspect ?? this.playerAspect,
        playerCustomAspect: playerCustomAspect ?? this.playerCustomAspect,
        playerScale: playerScale ?? this.playerScale,
        playerFlip: playerFlip ?? this.playerFlip,
        showSpeed: showSpeed ?? this.showSpeed,
        forceSoftwareDecode: forceSoftwareDecode ?? this.forceSoftwareDecode,
        playerLongPressRate: playerLongPressRate ?? this.playerLongPressRate,
        themeMode: themeMode ?? this.themeMode,
        viewMode: viewMode ?? this.viewMode,
        showViewToggle: showViewToggle ?? this.showViewToggle,
        mergeRecords: mergeRecords ?? this.mergeRecords,
        externalPlayerPath: externalPlayerPath ?? this.externalPlayerPath,
        externalPlayerPackage:
            externalPlayerPackage ?? this.externalPlayerPackage,
        externalPlayerLabel: externalPlayerLabel ?? this.externalPlayerLabel,
        detailPlayExternal: detailPlayExternal ?? this.detailPlayExternal,
        subtitleSize: subtitleSize ?? this.subtitleSize,
        subtitleSource: subtitleSource ?? this.subtitleSource,
        subtitleLanguage: subtitleLanguage ?? this.subtitleLanguage,
        updateUrl: updateUrl ?? this.updateUrl,
        showPerfHud: showPerfHud ?? this.showPerfHud,
      );
}
