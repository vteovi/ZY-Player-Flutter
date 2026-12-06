import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/video.dart';
import '../providers/app_state.dart';
import '../services/http_service.dart';
import '../services/system_control.dart';
import '../utils/app_colors.dart';
import '../utils/image_cache.dart';
import '../utils/poster_ratio.dart';
import '../utils/toast.dart';
import '../widgets/common_widgets.dart';
import '../widgets/video_card.dart';
import 'play_page.dart';

/// 详情页：海报 + 信息 + 收藏 + 选集播放
class DetailPage extends StatefulWidget {
  final String siteKey;
  final String videoId;

  /// 从收藏 / 历史的「外部播放」入口跳进来时置 true：详情加载完成后
  /// 自动弹出「选择集数 · 外部播放」，省掉用户再点一次外部播放按钮。
  /// 这些条目通常没存播放地址，只能回详情页重新取选集列表。
  final bool autoExternal;

  const DetailPage({
    super.key,
    required this.siteKey,
    required this.videoId,
    this.autoExternal = false,
  });

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  VideoDetail? _detail;
  bool _loading = true;
  String? _error;
  List<PlayItem> _playList = <PlayItem>[];

  /// 全部播放线路与当前选中项。聚合站（如 `ys.cxkjg.cn`）一部片子会有十几条
  /// 线路，集数与清晰度都不一样，得让用户自己挑。
  List<PlayLine> _lines = <PlayLine>[];
  int _lineIndex = 0;

  /// 每个线路标签的 GlobalKey：切线路后要靠它把选中项滚到线路条中间，
  /// 否则线路一多，选中的那一条可能停在屏幕外，用户看不到自己切到了哪。
  List<GlobalKey> _lineKeys = <GlobalKey>[];

  /// 本次横向滑动的累计位移，手指抬起时据此判断是「切换」还是「误触」。
  double _lineDragDx = 0;

  /// 宽屏简介是否已展开。收起时只显示 4 行 —— 长简介会把线路和按钮挤到
  /// 一屏之外，用户想点播放还得先滚动。
  bool _descExpanded = false;

  /// 宽屏剧集是否已展开全部。收起时只铺前 [_episodePreviewCount] 集：
  /// 几百集的剧全铺出来，线路区会变成一面墙，按钮又被挤到屏幕外。
  bool _episodeExpanded = false;

  static const int _episodePreviewCount = 24;

  /// 同站同类推荐（宽屏底部横排）。
  List<Video> _related = const <Video>[];
  bool _relatedLoading = false;

  @override
  void initState() {
    super.initState();
    // 海报框按图片真实比例算，比例是异步量出来的（首次多为「不知道」），
    // 量到后这里重排一次，把 2:3 的占位纠正成真实比例。
    PosterRatio.revision.addListener(_onPosterRatioChanged);
    _load();
  }

  @override
  void dispose() {
    PosterRatio.revision.removeListener(_onPosterRatioChanged);
    super.dispose();
  }

  void _onPosterRatioChanged() {
    if (!mounted) return;
    final pic = _detail?.pic ?? '';
    if (pic.isEmpty || PosterRatio.of(pic) == null) return;
    setState(() {});
  }

  /// 等海报解码完，把「宽 / 高」记进 [PosterRatio]。
  ///
  /// 同一 URL 只探一次；失败也放开标记，下次进详情还能再试。
  void _probePosterRatio(String pic) {
    if (pic.isEmpty || PosterRatio.of(pic) != null) return;
    if (!PosterRatio.beginProbe(pic)) return;
    final stream = CachedNetworkImageProvider(pic, cacheManager: AppImageCache.instance)
        .resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    var done = false;
    void finish() {
      if (done) return;
      done = true;
      PosterRatio.endProbe(pic);
      // 图片已在缓存里时回调是同步发生的，此时不能直接移除自己
      scheduleMicrotask(() => stream.removeListener(listener));
    }

    listener = ImageStreamListener(
      (info, _) {
        final w = info.image.width;
        final h = info.image.height;
        if (w > 0 && h > 0) PosterRatio.remember(pic, w / h);
        finish();
      },
      onError: (_, __) => finish(),
    );
    stream.addListener(listener);
  }

  /// 拉同站同类的片子当「同类推荐」。
  ///
  /// 用详情里带的 `tid`（源站分类 id）请求列表第一页，比按片名搜索准得多：
  /// 搜索会被副标题、标点干扰，还容易命中别的语言版本。
  Future<void> _loadRelated(VideoDetail detail) async {
    final tid = detail.tid;
    final site = context.read<AppState>().siteOf(widget.siteKey);
    if (site == null || tid.isEmpty) return;
    setState(() => _relatedLoading = true);
    try {
      final list = await HttpService.instance.fetchList(site, tid: tid, pg: 1);
      if (!mounted) return;
      setState(() {
        _related = list
            .where((v) => v.id != detail.id && v.name.isNotEmpty)
            .take(14)
            .toList();
        _relatedLoading = false;
      });
    } catch (_) {
      // 推荐是锦上添花，拉不到就当没有，不弹错误打扰用户
      if (mounted) setState(() => _relatedLoading = false);
    }
  }

  String get _recordKey => '${widget.siteKey}-${widget.videoId}';

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final site = context.read<AppState>().siteOf(widget.siteKey);
    if (site == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '未找到对应的视频源，可能已被移除';
        });
      }
      return;
    }
    try {
      final detail =
          await HttpService.instance.fetchDetail(site, widget.videoId);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _lines = detail?.lines ?? <PlayLine>[];
        _lineKeys = List<GlobalKey>.generate(
          _lines.length,
          (_) => GlobalKey(debugLabel: 'play-line'),
        );
        _lineIndex = _lines.isEmpty ? 0 : _lineIndex.clamp(0, _lines.length - 1);
        _playList = detail == null
            ? <PlayItem>[]
            : _buildPlayList(detail, widget.siteKey, widget.videoId);
        _loading = false;
        // 源站连通但没返回这条影片：多半是被下架 / 改版，给出比通用文案更准的提示
        _error = detail == null ? '源站未返回该影片的数据' : null;
      });
      // 海报框要按真实比例摆，这里把比例量出来（图片已在列表里缓存过时
      // 几乎瞬间返回，不会额外占带宽）。
      _probePosterRatio(detail?.pic ?? '');
      // 同站同类推荐：有 tid 才拉得到，没有就整块不出现
      if (detail != null) unawaited(_loadRelated(detail));
      // 收藏 / 历史条目没存播放地址，从那里点「外部播放」跳进来，
      // 详情加载好后直接弹选集，省掉再点一次「外部播放」按钮。
      if (widget.autoExternal && _playList.isNotEmpty) {
        _onExternalPlayTap();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = HttpService.describeRequestError(e);
      });
    }
  }

  /// 把当前线路的选集（「名称$地址」）解析成可播放项
  List<PlayItem> _buildPlayList(VideoDetail detail, String siteKey, String id) {
    final items = (_lineIndex >= 0 && _lineIndex < _lines.length)
        ? _lines[_lineIndex].items
        : detail.m3u8List;
    final result = <PlayItem>[];
    var num = 1;
    for (final raw in items) {
      final parts = raw.split('\$');
      // 源站集名优先：综艺按日期 / 期数上下集分集时（`261021偏爱日记`
      // `第1期上`），按序号重生成会把这类信息全抹掉。
      // 单片（只有一项）不显示集名，直接用影片名。
      final label = items.length > 1
          ? PlayItem.labelFrom(parts.length > 1 ? parts.first : '', num)
          : detail.name;
      String pick;
      if (parts.length > 1) {
        // 优先取 m3u8 地址，没有则退而取任意 http 地址，
        // 否则部分数据源（mp4 直链等）会解析不出可播放项
        final m3u8 = parts.where(
            (x) => x.contains('.m3u8') && x.startsWith('http'));
        final http = parts.where((x) => x.startsWith('http'));
        if (m3u8.isNotEmpty) {
          pick = m3u8.first;
        } else if (http.isNotEmpty) {
          pick = http.first;
        } else {
          pick = parts.last;
        }
      } else {
        pick = parts.isEmpty ? '' : parts.first;
      }
      if (pick.isEmpty) continue;
      result.add(PlayItem(
        index: raw,
        value: pick,
        label: label,
        siteKey: siteKey,
        videoId: id,
      ));
      num++;
    }
    return result;
  }

  /// 切换线路：只换选集列表，不重新请求（一次详情就把所有线路给全了）
  void _selectLine(int index) {
    final detail = _detail;
    if (detail == null || index == _lineIndex) return;
    if (index < 0 || index >= _lines.length) return;
    setState(() {
      _lineIndex = index;
      _playList = _buildPlayList(detail, widget.siteKey, widget.videoId);
      // 换了线路就是另一套集数，展开状态跟着归零，不然新线路一进来就铺几百集
      _episodeExpanded = false;
    });
    _revealLine(index);
  }

  /// 页面上左右滑动切换线路：向左滑看下一条，向右滑看上一条。
  ///
  /// 阈值取「横向拖动 48 逻辑像素」或「甩动速度 320 px/s」，满足任一即切换；
  /// 手指上下滚页面时总会带一点横向抖动，靠这个阈值挡掉，避免误切。
  void _handleLineSwipe(double dx, double velocity) {
    if (_lines.length < 2) return;
    if (dx.abs() < 48 && velocity.abs() < 320) return;
    final forward = dx.abs() >= 48 ? dx < 0 : velocity < 0;
    final next = forward ? _lineIndex + 1 : _lineIndex - 1;
    if (next < 0 || next >= _lines.length) {
      // 已经到头了：给一次轻触反馈，比「滑了没反应」更容易理解
      HapticFeedback.selectionClick();
      return;
    }
    HapticFeedback.selectionClick();
    _selectLine(next);
  }

  /// 把选中线路滚到线路条中央。
  ///
  /// `ensureVisible` 会顺着所有祖先滚动容器对齐，所以同时解决两件事：
  /// 横向把标签滚进可视区（还可能顺带露出相邻线路名），纵向在用户把页面
  /// 拖到底、线路条已经滚出屏幕时把它拉回来 —— 线路名始终看得见。
  void _revealLine(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index < 0 || index >= _lineKeys.length) return;
      final ctx = _lineKeys[index].currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        // 居中而不是贴边：两侧各留半个身位，暗示「还能继续滑」
        alignment: 0.5,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _toggleStar() async {
    final detail = _detail;
    if (detail == null) return;
    final state = context.read<AppState>();
    // 以 AppState 中的权威状态为准，不信任本页缓存的 _starred：
    // 从播放页返回后本地状态可能过期，导致对已存在的收藏重复 add（返回 false → 添加失败）。
    final starred = state.isStarred(_recordKey);
    // 收藏时连当前线路第一集的集名 / 地址一起存：以前只存元数据，
    // 收藏条目没有 url，「外部播放」只能跳回详情页重新选集。
    final first = _playList.isNotEmpty ? _playList.first : null;
    final item = RecordItem(
      key: _recordKey,
      label: first?.label ?? '',
      url: first?.value ?? '',
      id: detail.id,
      tid: detail.tid,
      name: detail.name,
      type: detail.type,
      pic: detail.pic,
      lang: detail.lang,
      area: detail.area,
      year: detail.year,
      note: detail.note,
      actor: detail.actor,
      director: detail.director,
      des: detail.des,
      last: detail.last,
    );
    final ok = starred
        ? await state.removeStar(_recordKey)
        : await state.addStar(item);
    if (!mounted) return;
    showToast(
      context,
      ok
          ? (starred ? '移除收藏成功' : '添加收藏成功')
          : (starred ? '移除收藏失败' : '添加收藏失败'),
      success: ok,
    );
  }

  Future<void> _addHistory(PlayItem item) async {
    final detail = _detail;
    if (detail == null) return;
    final state = context.read<AppState>();
    // 开始播放即刷新历史 ts（重播会置顶）；touchHistory 内部按 key upsert 并保留进度
    await state.touchHistory(RecordItem(
      key: _recordKey,
      label: item.label,
      url: item.value,
      id: detail.id,
      tid: detail.tid,
      name: detail.name,
      type: detail.type,
      pic: detail.pic,
      lang: detail.lang,
      area: detail.area,
      year: detail.year,
      note: detail.note,
      actor: detail.actor,
      director: detail.director,
      des: detail.des,
      last: detail.last,
    ));
  }

  void _openPlay(PlayItem item) {
    _addHistory(item);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayPage(
          siteKey: item.siteKey,
          videoId: item.videoId,
          title: item.label,
          url: item.value,
          initialLine: _lineIndex,
        ),
      ),
    );
  }

  Future<void> _onPlayTap() async {
    if (_playList.isEmpty) {
      showToast(context, '没有解析到可播放地址', success: false);
      return;
    }
    // 绿色播放按钮交给内置播放页还是外部播放器，由收藏左边的切换按钮决定，
    // 选择存在 config 里、全局生效。外部播放同样先选集，只是把选中的地址
    // 交给系统 / 指定播放器，而不是自己起播放页。
    final external = context.read<AppState>().config.detailPlayExternal;
    if (_playList.length == 1) {
      if (external) {
        await _openExternal(_playList.first);
      } else {
        _openPlay(_playList.first);
      }
      return;
    }
    _showPlayPicker(external: external);
  }

  /// 宽屏用：剧集网格里点某一集，直接按「内部 / 外部播放」开关打开，
  /// 不再走底部选集面板 —— 网格就摆在右栏，弹面板纯属多一步。
  void _playItem(PlayItem item) {
    final external = context.read<AppState>().config.detailPlayExternal;
    if (external) {
      unawaited(_openExternal(item));
    } else {
      _openPlay(item);
    }
  }

  /// 宽屏的绿色播放按钮：直接播当前线路第一集（选集靠下面的网格）。
  void _playFirst() {
    if (_playList.isEmpty) {
      showToast(context, '没有解析到可播放地址', success: false);
      return;
    }
    _playItem(_playList.first);
  }

  /// 用外部播放器打开：与内置播放一样先选集，再交给系统选择器
  Future<void> _onExternalPlayTap() async {
    if (_playList.isEmpty) {
      showToast(context, '没有解析到可播放地址', success: false);
      return;
    }
    if (_playList.length == 1) {
      await _openExternal(_playList.first);
      return;
    }
    _showPlayPicker(external: true);
  }

  Future<void> _openExternal(PlayItem item) async {
    // 与内置播放一致，先记一条播放记录
    _addHistory(item);
    final config = context.read<AppState>().config;
    final status = await SystemControl.openWithExternalPlayer(
      url: item.value,
      title: item.label.isNotEmpty ? item.label : (_detail?.name ?? ''),
      customPath: config.externalPlayerPath,
      package: config.externalPlayerPackage,
    );
    if (!mounted) return;
    switch (status) {
      case 'no_app':
        showToast(context, '没找到能播放该地址的播放器', success: false);
      case 'no_player':
        showToast(context, '所选播放器打不开该地址，请到设置重新选择', success: false);
      case 'no_url':
        showToast(context, '没有可播放的地址', success: false);
      case 'error':
        showToast(context, '调起外部播放失败', success: false);
      default:
        // ok：系统选择器已经弹出来了，不用再打扰用户
        break;
    }
  }

  /// [external] 为 true 时，选中的集数交给外部播放器而不是内置播放页
  void _showPlayPicker({bool external = false}) {
    // 只有综艺那种长集名（`261021偏爱日记`）才需要留两行高度；
    // 普通剧集全是「第01集」，保持原来的紧凑单行，别让所有人都变大。
    final hasLongLabel = _playList.any((e) => e.label.runes.length > 5);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  external ? '选择集数 · 外部播放' : '选择集数',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: GridView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(12),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                    childAspectRatio: hasLongLabel ? 1.7 : 2,
                  ),
                  itemCount: _playList.length,
                  itemBuilder: (context, index) {
                    final item = _playList[index];
                    return OutlinedButton(
                      onPressed: () {
                        Navigator.of(context).pop();
                        if (external) {
                          _openExternal(item);
                        } else {
                          _openPlay(item);
                        }
                      },
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                      ),
                      child: Text(
                        item.label,
                        maxLines: hasLongLabel ? 2 : 1,
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11.5, height: 1.2),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _onCopyUrl() async {
    if (_playList.isEmpty) {
      showToast(context, '没有可复制的地址', success: false);
      return;
    }
    await Clipboard.setData(ClipboardData(text: _playList.first.value));
    if (!mounted) return;
    showToast(context, '播放地址已复制到剪贴板');
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return Scaffold(
      body: Stack(
        children: [
          if (_detail != null && _detail!.pic.isNotEmpty)
            Positioned.fill(child: _buildBlurBackground()),
          Positioned.fill(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : (_detail == null
                    ? EmptyHint(
                        message: _error ?? '获取详情失败',
                        icon: Icons.error_outline,
                        actionText: '重试',
                        onAction: _load,
                      )
                    : _buildContent(size)),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _circleButton(
                      icon: Icons.arrow_back,
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _circleButton({required IconData icon, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.75),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, size: 20, color: const Color(0xFF303133)),
      ),
    );
  }

  Widget _buildBlurBackground() {
    return Opacity(
      opacity: 0.55,
      child: ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: Image(
          image: CachedNetworkImageProvider(
            _detail!.pic,
            cacheManager: AppImageCache.instance,
          ),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          errorBuilder: (_, __, ___) => const SizedBox.shrink(),
        ),
      ),
    );
  }

  /// 宽屏断点：到这个宽度就把详情拆成左右两栏。
  ///
  /// 阈值取 900 而不是 600：600 只是平板竖屏，一列海报加一列文字还撑得住；
  /// 真正需要换排版的是桌面窗口和横屏平板 —— 单栏时海报被拉到满屏宽、
  /// 简介一行两百多字符，读起来很累，右侧还留一大片空白。
  static const double _wideBreakpoint = 900;

  /// 单栏布局的最大内容宽度。窗口再宽也不把卡片拉满，避免一片大白。
  static const double _narrowMaxWidth = 720;

  Widget _buildContent(Size size) {
    final detail = _detail!;
    final body = size.width >= _wideBreakpoint
        ? _buildWideBody(size, detail)
        : _buildNarrowBody(size, detail);
    // 只有一条线路时不必挂横向手势，省得和纵向滚动、文字选择互相争抢
    if (_lines.length < 2) return body;
    return GestureDetector(
      // 水平和纵向滚动各认各的方向，手指往上推仍然正常翻页
      onHorizontalDragStart: (_) => _lineDragDx = 0,
      onHorizontalDragUpdate: (d) => _lineDragDx += d.delta.dx,
      onHorizontalDragEnd: (d) {
        final dx = _lineDragDx;
        _lineDragDx = 0;
        _handleLineSwipe(dx, d.primaryVelocity ?? 0);
      },
      child: body,
    );
  }

  /// 竖屏 / 窄窗口：海报在上、信息卡片在下，卡片上沿压着收藏与播放。
  Widget _buildNarrowBody(Size size, VideoDetail detail) {
    return SingleChildScrollView(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _narrowMaxWidth),
          child: Column(
            children: [
              SizedBox(height: size.height * 0.1),
              _buildPosterCard(
                detail,
                // 单栏内容限宽 720，两侧各留一点空气
                maxWidth: math.min(size.width, _narrowMaxWidth) - 24,
                maxHeight: size.height * 0.36,
              ),
              SizedBox(height: math.max(0, size.height * 0.08 - _actionLane)),
              _buildInfoSection(detail),
            ],
          ),
        ),
      ),
    );
  }

  /// 宽屏：左海报常驻、右信息独立滚动。
  ///
  /// 桌面窗口通常很宽很矮，单栏时海报占满一屏、想改线路还得往下滚。
  /// 拆成两栏后左边海报一直看得见，右边一屏内就能读完简介并点播放。
  Widget _buildWideBody(Size size, VideoDetail detail) {
    // 左栏给固定宽度，海报再按自身比例在栏内居中 —— 这样右侧信息卡的宽度
    // 不会因为这张海报是竖版还是横版而左右跳。
    final wantWidth = (size.width * 0.26).clamp(220.0, 360.0);
    final maxHeight = math.max(180.0, size.height - 76);
    return Padding(
      // 顶部让出返回按钮的位置，否则海报会压在它下面
      padding: const EdgeInsets.fromLTRB(32, 60, 32, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: wantWidth,
            child: Align(
              alignment: Alignment.topCenter,
              child: _buildPosterCard(detail,
                  maxWidth: wantWidth, maxHeight: maxHeight),
            ),
          ),
          const SizedBox(width: 28),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 32),
              child: _buildWideInfoCard(detail),
            ),
          ),
        ],
      ),
    );
  }

  /// 海报卡片：白描边 + 投影，保持原来的视觉。
  ///
  /// 尺寸按图片**真实比例**贴合到 `maxWidth × maxHeight` 里，不裁切：采集站的
  /// 海报有竖版、方版、也有横版剧照，早先宽屏按 2:3 硬裁，人物和片名会被切掉
  /// 一条。比例还没量出来时先按 [PosterRatio.fallback] 占位，量到后 `revision`
  /// 通知重排一次。
  Widget _buildPosterCard(VideoDetail detail,
      {required double maxWidth, required double maxHeight}) {
    final box = _posterFitSize(detail.pic, maxWidth, maxHeight);
    return Container(
      width: box.width,
      height: box.height,
      decoration: BoxDecoration(
        color: Colors.black,
        border: Border.all(color: Colors.white, width: 3),
        boxShadow: const [
          BoxShadow(color: Color(0x55ACACAC), blurRadius: 20),
        ],
      ),
      child: detail.pic.isEmpty
          ? const SizedBox.expand()
          : CachedNetworkImage(
              imageUrl: detail.pic,
              cacheManager: AppImageCache.instance,
              width: box.width,
              height: box.height,
              // 框的比例就是图片比例，cover 与 contain 结果一样；用 contain
              // 图的是万一比例还没量准，最多留边，绝不会切掉画面。
              fit: BoxFit.contain,
              // 详情大图是焦点图，给到 600px 宽解码，清晰又不浪费内存
              memCacheWidth: 600,
              placeholder: (_, __) => const Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
              errorWidget: (_, __, ___) => const Center(
                child: Icon(Icons.broken_image, size: 40, color: Colors.white70),
              ),
            ),
    );
  }

  /// 把海报按真实比例贴合到给定框内，返回实际绘制尺寸（宽 / 高）。
  static Size _posterFitSize(String pic, double maxWidth, double maxHeight) {
    final ratio = PosterRatio.ofOrFallback(pic); // 宽 / 高
    var w = maxWidth;
    var h = w / ratio;
    // 超高海报（1:2 以上）会把高度顶爆，改成按高度封顶、宽度反推
    if (h > maxHeight) {
      h = maxHeight;
      w = h * ratio;
    }
    return Size(w, h);
  }

  /// 悬浮按钮（收藏 / 播放）所需的上方透明空间高度。
  ///
  /// 这两个按钮要压在白卡片的上沿之上，看上去是「浮」在卡片外面的。
  /// 但如果直接用 `Positioned(top: -56)` 摆到 Stack 外面，虽然画得出来，
  /// **命中测试会失效**：Flutter 要求触点落在父节点尺寸内才会往下传递，
  /// 于是按钮变成看得见点不动。这里改为先用 Padding 预留一段透明区域
  /// （[_actionLane]），按钮落在这段区域内，卡片随即下移，视觉位置不变。
  static const double _actionLane = 76;

  Widget _buildInfoSection(VideoDetail detail) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: _actionLane),
          child: _buildInfoCard(detail),
        ),
        // 播放方式切换：决定绿色播放按钮走内置播放页还是外部播放器
        Positioned(
          top: _actionLane - 20,
          right: 174,
          child: _buildPlayModeToggle(isDark: isDark),
        ),
        // 收藏：圆心落在卡片上沿（原设计的 top:-28 换算而来）
        Positioned(
          top: _actionLane - 28,
          right: 116,
          child: _actionButton(
            icon: context.watch<AppState>().isStarred(_recordKey)
                ? Icons.star
                : Icons.star_border,
            color: context.watch<AppState>().isStarred(_recordKey)
                ? const Color(0xFFFF4445)
                : (isDark ? Colors.white70 : const Color(0xFF606266)),
            onTap: _toggleStar,
          ),
        ),
        // 绿色播放按钮：圆心同样压在卡片上沿
        Positioned(
          top: _actionLane - 40,
          right: 40,
          child: _actionButton(
            icon: Icons.play_circle_filled,
            color: const Color(0xFF6DD143),
            size: 62,
            onTap: _onPlayTap,
          ),
        ),
      ],
    );
  }

  Widget _buildInfoCard(VideoDetail detail) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkBg : Colors.white,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 28, 24, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildDetailText(detail),
          const SizedBox(height: 16),
          if (_lines.length > 1) ...[
            _buildLineBar(),
            const SizedBox(height: 12),
          ],
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _onPlayTap,
              icon: const Icon(Icons.play_arrow),
              label: Text(_playList.length > 1
                  ? '播放（共 ${_playList.length} 集）'
                  : '立即播放'),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _onExternalPlayTap,
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('外部播放'),
            ),
          ),
          const SizedBox(height: 10),
          // 复制地址以前藏在右上角那个「 ⋮ 」里，点一下没任何视觉反馈，
          // 很多人以为那是菜单。挪到底部和播放并排，意图一眼就明白。
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _onCopyUrl,
              icon: const Icon(Icons.copy_all_outlined, size: 18),
              label: const Text('复制播放地址'),
            ),
          ),
        ],
      ),
    );
  }

  /// 片名 / 年份地区 / 导演 / 演员 / 简介。长按可自由选中复制，
  /// 桌面端可直接鼠标拖选。
  ///
  /// 按钮不放进 SelectionArea：选择手势（长按拖动）和按钮点击要在手势竞技场里
  /// 抢，混在一起容易出现「长按按钮变成选文字」。
  Widget _buildDetailText(VideoDetail detail, {bool collapsible = false}) {
    // 4 行大约 110 字，按字数粗判要不要给「展开」。宽屏信息卡宽度会变，
    // 这个阈值只能近似 —— 宁可多给一个按钮，也别让长简介没入口。
    final canFold = collapsible && detail.des.runes.length > 110;
    final folded = canFold && !_descExpanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectionArea(
          contextMenuBuilder: _buildSelectionToolbar,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                detail.name,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final text in [
                    detail.area,
                    detail.lang,
                    detail.type,
                    detail.year,
                    detail.note,
                  ])
                    if (text.isNotEmpty) Text(text),
                ],
              ),
              const SizedBox(height: 12),
              if (detail.director.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('导演: ${detail.director}'),
                ),
              if (detail.actor.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('演员: ${detail.actor}'),
                ),
              if (detail.des.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '简介: ${detail.des}',
                    maxLines: folded ? 4 : null,
                    overflow: folded ? TextOverflow.ellipsis : null,
                  ),
                ),
            ],
          ),
        ),
        // 「展开」放在 SelectionArea 外面：长按拖动选文字和按钮点击要在
        // 手势竞技场里抢，混在一起容易变成「长按按钮开始选字」。
        if (canFold)
          TextButton(
            onPressed: () => setState(() => _descExpanded = !_descExpanded),
            style: TextButton.styleFrom(
              padding: EdgeInsets.zero,
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              alignment: Alignment.centerLeft,
              visualDensity: VisualDensity.compact,
            ),
            child: Text(
              _descExpanded ? '收起简介' : '展开全部简介',
              style: const TextStyle(fontSize: 12),
            ),
          ),
      ],
    );
  }

  /// 宽屏右侧信息卡：四角圆角浮起，操作放卡片内部。
  ///
  /// 窄屏那套「按钮压在卡片上沿」在宽屏没意义 —— 右边本来就是一张独立卡片，
  /// 操作直接排在卡片顶部更自然，也不会和返回键、左侧海报抢位置。
  Widget _buildWideInfoCard(VideoDetail detail) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final starred = context.watch<AppState>().isStarred(_recordKey);
    return Container(
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkBg : Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [
          BoxShadow(color: Color(0x33000000), blurRadius: 18),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(26, 20, 26, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 顶部操作区：播放方式切换 + 收藏 + 绿色播放
          Row(
            children: [
              const Spacer(),
              _buildPlayModeToggle(isDark: isDark),
              const SizedBox(width: 10),
              _actionButton(
                icon: starred ? Icons.star : Icons.star_border,
                color: starred
                    ? const Color(0xFFFF4445)
                    : (isDark ? Colors.white70 : const Color(0xFF606266)),
                onTap: _toggleStar,
              ),
              const SizedBox(width: 14),
              _actionButton(
                icon: Icons.play_circle_filled,
                color: const Color(0xFF6DD143),
                size: 54,
                // 宽屏右栏已经有集数网格，按钮直接播第一集，不再弹选集面板
                onTap: _playFirst,
              ),
            ],
          ),
          const SizedBox(height: 4),
          _buildDetailText(detail, collapsible: true),
          const SizedBox(height: 16),
          _buildWideEpisodes(),
          const Divider(height: 1),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _playFirst,
                  icon: const Icon(Icons.play_arrow),
                  label: Text(_playList.length > 1
                      ? '播放（共 ${_playList.length} 集）'
                      : '立即播放'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                onPressed: _onExternalPlayTap,
                icon: const Icon(Icons.open_in_new, size: 18),
                label: const Text('外部播放'),
              ),
              const SizedBox(width: 10),
              Tooltip(
                message: '复制播放地址',
                child: OutlinedButton(
                  onPressed: _onCopyUrl,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    minimumSize: const Size(0, 40),
                  ),
                  child: const Icon(Icons.copy_all_outlined, size: 18),
                ),
              ),
            ],
          ),
          _buildRelatedSection(),
        ],
      ),
    );
  }

  /// 宽屏的「线路 + 剧集」区：线路竖排在左，集数网格在右。
  ///
  /// 聚合站一部片子十几条线路，横着排只能靠滑、扫不全；竖排一列一眼看完。
  /// 集数默认只铺前 [_episodePreviewCount] 集，剩下的点「显示全部」——
  /// 几百集全铺开会把播放按钮挤出屏幕，反而更难用。
  Widget _buildWideEpisodes() {
    final total = _playList.length;
    if (total == 0) {
      return const Padding(
        padding: EdgeInsets.only(top: 4),
        child: Text('没有解析到可播放地址', style: TextStyle(fontSize: 12.5)),
      );
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final subColor = isDark ? Colors.white70 : const Color(0xFF606266);
    final multiLine = _lines.length > 1;
    final showAll = _episodeExpanded || total <= _episodePreviewCount;
    final count = showAll ? total : _episodePreviewCount;
    final lineName = (_lineIndex >= 0 && _lineIndex < _lines.length)
        ? _lines[_lineIndex].name
        : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                lineName.isEmpty ? '选集（$total 集）' : '选集 · $lineName（$total 集）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: subColor.withValues(alpha: 0.9),
                ),
              ),
            ),
            if (!showAll)
              Text(
                '仅显示前 $count 集',
                style: TextStyle(
                  fontSize: 11,
                  color: subColor.withValues(alpha: 0.65),
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (multiLine) ...[
              SizedBox(
                width: 116,
                child: ConstrainedBox(
                  // 线路一多就超高，给个上限让它自己滚，别把整张卡片顶长
                  constraints: const BoxConstraints(maxHeight: 244),
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        for (var i = 0; i < _lines.length; i++) ...[
                          if (i > 0) const SizedBox(height: 6),
                          _buildWideLineTile(i),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
            ],
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  // 一格约 66px 起步：窗口再宽也不会把集数拉成一条细长条
                  final cols = (box.maxWidth / 66).floor().clamp(4, 10);
                  return GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    padding: EdgeInsets.zero,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                      childAspectRatio: 2.2,
                    ),
                    itemCount: count,
                    itemBuilder: (context, i) => _buildEpisodeTile(i),
                  );
                },
              ),
            ),
          ],
        ),
        if (!showAll)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _episodeExpanded = true),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
              child: Text(
                '显示全部 $total 集',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
      ],
    );
  }

  /// 宽屏左侧的线路条目（竖排）：名字 + 集数两行，选中整块高亮。
  Widget _buildWideLineTile(int index) {
    final line = _lines[index];
    final selected = index == _lineIndex;
    final accent = Theme.of(context).colorScheme.primary;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final subColor = isDark ? Colors.white70 : const Color(0xFF606266);
    return InkWell(
      // 当前线路再点一次没有意义，只是空转重建列表
      onTap: selected ? null : () => _selectLine(index),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? accent : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? accent : Theme.of(context).dividerColor,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              line.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: selected ? Colors.white : null,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              '${line.length} 集',
              style: TextStyle(
                fontSize: 10.5,
                color: selected
                    ? Colors.white70
                    : subColor.withValues(alpha: 0.7),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEpisodeTile(int index) {
    final item = _playList[index];
    return OutlinedButton(
      onPressed: () => _playItem(item),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        minimumSize: const Size(0, 30),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12),
      ),
      child: Text(
        item.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  /// 宽屏底部的同站同类推荐：横排一列小海报，点开直接进对应详情。
  ///
  /// 拉不到（源站没有 tid、请求失败）就整块不出现，不留一个空标题。
  Widget _buildRelatedSection() {
    if (_related.isEmpty && !_relatedLoading) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 18),
        const Divider(height: 1),
        const SizedBox(height: 14),
        Row(
          children: [
            const Text(
              '同类推荐',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            if (_relatedLoading)
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
          ],
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 198,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: _related.length,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (context, i) =>
                _buildRelatedCard(_related[i], isDark: isDark),
          ),
        ),
      ],
    );
  }

  Widget _buildRelatedCard(Video video, {required bool isDark}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => DetailPage(
              siteKey: widget.siteKey,
              videoId: video.id,
            ),
          ),
        );
      },
      child: SizedBox(
        width: 104,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              // 小图统一 2:3 才排得齐，这里裁一点无所谓
              child: AspectRatio(
                aspectRatio: 2 / 3,
                child: PosterCover(
                  pic: video.pic,
                  isDark: isDark,
                  memCacheWidth: 240,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              video.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11.5, height: 1.25),
            ),
          ],
        ),
      ),
    );
  }

  /// 线路选择条：横滑一排「金鹰 19集 / 闪电 16集 / …」
  ///
  /// 只在多于一条线路时出现。早期实现只把 `vod_play_url` 的第一段当全集，
  /// 聚合站的其余线路（集数、清晰度、可用性都不同）全被丢弃，用户既看不到
  /// 也不知道有替补。
  Widget _buildLineBar() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final line = _lines[_lineIndex];
    final hintColor = (isDark ? Colors.white70 : const Color(0xFF606266))
        .withValues(alpha: 0.8);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '播放线路 · ${line.name}（${_playList.length} 集）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: isDark ? Colors.white70 : const Color(0xFF606266),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // 手势没有视觉入口，给一行小字说明，否则没人知道能滑
            Icon(Icons.swipe, size: 13, color: hintColor),
            const SizedBox(width: 3),
            Text(
              '左右滑动切换',
              style: TextStyle(fontSize: 11, color: hintColor),
            ),
          ],
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < _lines.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                _buildLineChip(i),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLineChip(int index) {
    final line = _lines[index];
    final selected = index == _lineIndex;
    final accent = Theme.of(context).colorScheme.primary;
    return InkWell(
      // 当前线路再点一次没有意义，只是空转重建列表
      onTap: selected ? null : () => _selectLine(index),
      borderRadius: BorderRadius.circular(16),
      child: Container(
        // key 挂在这里，切换后据此把标签滚进可视区
        key: index < _lineKeys.length ? _lineKeys[index] : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? accent : Colors.transparent,
          border: Border.all(
            color: selected ? accent : Theme.of(context).dividerColor,
          ),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          '${line.name} ${line.length}集',
          style: TextStyle(
            fontSize: 12,
            color: selected ? Colors.white : null,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  /// 选中文字后弹出的菜单，把系统默认的英文 Copy / Select all 换成中文。
  ///
  /// 没有引入 `flutter_localizations`：那会把几十种语言的资源全打进 APK
  /// （包体明显变大），而这里只需要两个按钮的文案。其余 `ContextMenuButtonType`
  /// （比如系统自带的其他项）原样保留，不丢功能。
  Widget _buildSelectionToolbar(
    BuildContext context,
    SelectableRegionState state,
  ) {
    final items = <ContextMenuButtonItem>[
      for (final item in state.contextMenuButtonItems)
        switch (item.type) {
          ContextMenuButtonType.copy =>
            ContextMenuButtonItem(label: '复制', onPressed: item.onPressed),
          ContextMenuButtonType.selectAll =>
            ContextMenuButtonItem(label: '全选', onPressed: item.onPressed),
          _ => item,
        },
    ];
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: items,
    );
  }

  /// 播放方式切换：决定绿色播放按钮走内置播放页还是外部播放器。
  ///
  /// 做成带字的胶囊而不是纯图标圆点：这个位置已经压着收藏和播放两个圆按钮，
  /// 再加一个无字圆点没人猜得出是干什么的。切到外部播放时整枚变橙色，
  /// 一眼能看出「绿色按钮现在不再等于内置播放」。
  Widget _buildPlayModeToggle({required bool isDark}) {
    final external = context.watch<AppState>().config.detailPlayExternal;
    final fg = external
        ? const Color(0xFFFF8F1F)
        : (isDark ? Colors.white70 : const Color(0xFF606266));
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () async {
        final next = !external;
        // 先落盘再提示：设置页 / 备份恢复都读 config，切完就算这次不播也记住
        await context.read<AppState>().setDetailPlayExternal(next);
        if (!mounted) return;
        showToast(
          context,
          next ? '绿色按钮将用外部播放器打开' : '绿色按钮将用内置播放器打开',
        );
      },
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: isDark ? AppColors.darkBg : Colors.white,
          borderRadius: BorderRadius.circular(17),
          border: Border.all(
            color: external
                ? const Color(0xFFFF8F1F).withValues(alpha: 0.55)
                : (isDark ? Colors.white24 : const Color(0xFFF8F8F8)),
          ),
          boxShadow: const [
            BoxShadow(color: Color(0x22000000), blurRadius: 6),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              external ? Icons.open_in_new : Icons.smartphone,
              size: 15,
              color: fg,
            ),
            const SizedBox(width: 4),
            Text(
              external ? '外部播放' : '内部播放',
              style: TextStyle(
                fontSize: 11.5,
                color: fg,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _actionButton({
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
    double size = 30,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          // 压在模糊海报上：纯黑 + 已有的白色描边即可，不必再提亮底色
          color: isDark ? AppColors.darkBg : Colors.white,
          shape: BoxShape.circle,
          border: Border.all(
            color: isDark ? Colors.white24 : const Color(0xFFF8F8F8),
          ),
          boxShadow: const [
            BoxShadow(color: Color(0x22000000), blurRadius: 6),
          ],
        ),
        child: Icon(icon, color: color, size: size),
      ),
    );
  }
}
