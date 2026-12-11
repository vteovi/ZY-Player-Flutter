import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../models/subtitle.dart';
import '../models/video.dart';
import '../providers/app_state.dart';
import '../services/http_service.dart';
import '../services/online_subtitle.dart';
import '../services/parse_service.dart';
import '../services/system_control.dart';
import '../services/video_network_stats.dart';
import '../services/video_size_watcher.dart';
import '../services/zy_database.dart';
import '../utils/player_options.dart';
import '../utils/toast.dart';
import '../widgets/subtitle_sheet.dart';
import '../widgets/video_card.dart';

/// 播放页：视频播放 + 画面比例/大小调节 + 选集 + 收藏 + 自动记录进度
class PlayPage extends StatefulWidget {
  final String siteKey;
  final String videoId;
  final String title;
  final String url;
  final double initialTime;

  /// 从详情页带过来的线路序号（聚合站一部片有十几条线路）。
  /// 直接进（历史 / 收藏）时为 0，进页面后从详情接口拿到全部线路再按序选用。
  final int initialLine;

  const PlayPage({
    super.key,
    required this.siteKey,
    required this.videoId,
    required this.title,
    required this.url,
    this.initialTime = 0,
    this.initialLine = 0,
  });

  @override
  State<PlayPage> createState() => _PlayPageState();
}

class _PlayPageState extends State<PlayPage> {
  static const Color _accent = Color(0xFF1E88E5);

  /// 画中画通道：既用于「请求进入 PiP」(invokeMethod enterPip)，
  /// 也用于接收原生侧回传的 PiP 模式变化事件 (onPipModeChanged)。
  final MethodChannel _pipChannel = const MethodChannel('com.zy.player/pip');

  /// 桌面端窗口通道：处理「真正窗口全屏」(enterFullscreen/exitFullscreen)。
  /// Android/iOS 不走窗口级全屏（系统级全屏由 SystemChrome 处理），无此通道。
  final MethodChannel _windowChannel =
      const MethodChannel('com.zy.player/window');

  /// 竖屏时画面区域最多占屏幕高度的比例，防止 9:16 这类竖版比例把布局撑爆
  static const double _portraitMaxHeightRatio = 0.42;

  /// 非全屏时切换成「左画面 + 右详情」两栏的宽度阈值。
  ///
  /// 840 的来历：横屏平板（1280×800、1080×810、1024×768）都远超它，而分栏后左栏
  /// 至少要放得下 8 个等宽控制按钮 + 一条进度条，低于这个宽度就挤得没法看了。
  /// 同时要求「宽 > 高」——竖屏平板（如 1024×1366）用原来的「上画面下详情」更合适，
  /// 硬分栏只会把画面压小。
  static const double _splitWideThreshold = 840;

  /// 桌面端小窗（模拟画中画）的缩放把手尺寸：边缘条宽 / 角块边长（逻辑像素）。
  static const double _kPipEdge = 8;
  static const double _kPipCorner = 22;

  /// Win32 边框命中码（与 windows.h 的 HT* 常量一致），传给原生 startPipResize。
  static const int _kHtLeft = 10;
  static const int _kHtRight = 11;
  static const int _kHtTop = 12;
  static const int _kHtTopLeft = 13;
  static const int _kHtTopRight = 14;
  static const int _kHtBottom = 15;
  static const int _kHtBottomLeft = 16;
  static const int _kHtBottomRight = 17;

  /// 内置播放器请求头：很多影视源站/CDN 会按 User-Agent 拦掉 ExoPlayer 的
  /// `ExoPlayer/2.x` UA（返回 403 或 HTML 而非视频流），导致「播放失败」。
  /// 带上浏览器 UA 后大多能直接过。Referer 一般不强制（外部播放器也没带却能播），
  /// 故这里只补 UA，避免乱带 Referer 反而被严格防盗链拦。
  static const Map<String, String> _kPlayerHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
  };

  late VideoPlayerController _controller;

  /// 播放器换手的代次。首播 / 切集 / 切线路 / 重试，每换一次地址 +1。
  ///
  /// 为什么必须有：解析接口动辄几百毫秒到几秒，这段时间用户完全可以再点一集。
  /// 两套换手的异步步骤会交叉——A 还在 `initialize()`，B 已经在 dispose 同一个
  /// 控制器，播放器的原生对象和纹理就会在「半初始化」状态被释放。安卓上这
  /// 表现为**原生崩溃**，栈落在 libflutter.so 的纹理注册表里
  /// （`pthread_mutex_lock` 拿到已释放对象的锁），Dart 侧连异常都抓不到。
  ///
  /// 规则：每个会改播放地址的异步流程开头领一个代次，每个 await 回来后比对
  /// 一次；代次变了就直接退出，收尾交给更新的那一次。
  int _playGen = 0;

  Timer? _historyTimer;

  bool _initialized = false;
  bool _hasError = false;
  /// 最近一次播放错误的原始描述（来自异常或 ExoPlayer 的 errorDescription），
  /// 用于在失败界面展示，便于定位是 403 / mime / codec 哪种问题。
  String? _lastError;
  bool _fullscreen = false;

  /// 是否处于系统画中画（PiP）模式。进入后隐藏一切 Flutter UI（标题栏 / 进度条 /
  /// 控制按钮 / 详情），只留纯播放画面，让 PiP 窗口里是「全屏视频」而非缩小的整页。
  bool _inPip = false;

  /// 桌面端是否处于「真正窗口全屏」(无边框铺满整个显示器，盖住任务栏)。
  /// 与「填满窗口」(_fullscreen 在桌面只是视频铺满应用窗口) 区分。
  bool _nativeFullscreen = false;

  /// 桌面端窗口形状切换（全屏 / 画中画）期间为 true：此时临时把视频纹理从
  /// 控件树里摘掉（换成纯黑占位），见 [_detachVideoForWindowChange]。
  bool _windowSwitching = false;

  /// 桌面端窗口形状切换进行中（防连点重入）。
  bool _windowChangeBusy = false;

  /// 是否桌面平台（Windows/macOS/Linux）——这些平台需要窗口级原生操作
  /// （画中画浮窗、真正全屏），且 SystemChrome 的沉浸模式对它们无效。
  bool get _isDesktop {
    final p = Theme.of(context).platform;
    return p == TargetPlatform.windows ||
        p == TargetPlatform.macOS ||
        p == TargetPlatform.linux;
  }

  /// 当前画面比例 / 大小（初始化时从设置读入，改动后写回）
  late AspectOption _aspect;
  late ScaleOption _scaleMode;

  /// 画面（比例 + 大小）面板是否展开。
  ///
  /// 这两项以前各占一个按钮、各开一个面板，但它们调的都是「画面怎么摆」，
  /// 摆出来经常是同一个效果，用户容易以为功能重复。合并成一个「画面」按钮、
  /// 一个面板里分两段，点开就能一起看到。
  bool _screenPanelOpen = false;

  // ---- 画面手势（竖屏 / 全屏同一套）：左半屏上下滑调亮度，右半屏调音量 ----

  /// 当前亮度 / 音量，0.0 ~ 1.0（进入页面时从系统读一次）
  double _brightness = 0.5;
  double _volume = 0.5;

  /// 手势进行中：是否显示 HUD、调的是哪一项、当前值
  bool _gestureActive = false;
  bool _gestureIsBrightness = true;
  double _gestureValue = 0.5;

  /// 一次满屏滑动对应的像素高度（在 build 里按实际尺寸算）
  double _gestureSpan = 400;

  /// 手动交换宽高：纠正「竖屏视频被上报成横屏」的源，来自设置
  bool _flip = false;

  // ---- 全屏网速显示（设置里的「显示实时下载速度」）----

  /// 是否显示实时网速，进入页面时从设置读一次
  bool _showSpeed = false;

  /// 网速轮询（只在全屏 + 开关打开时跑）
  Timer? _statsTimer;
  PlayerNetworkStats? _netStats;

  // ---- 全屏左右滑动快进 / 快退 ----

  /// 滑动 seek 进行中
  bool _seekActive = false;

  // ---- 跳转等待反馈（画面中央转圈）----

  /// 用户主动跳转（点/拖进度条、全屏横滑快进）后，到画面恢复之间在画面中央
  /// 转圈。
  ///
  /// 不用 `value.isBuffering` 自动推断：fvp（Windows）的缓冲标志上报时机和
  /// ExoPlayer 不一致，漏报会让转圈永远挂着、误报会让它正常播放时闪。这里
  /// 完全由「发起 seek」和「position 到达目标」两端界定，跨平台行为一致。
  bool _seekBusy = false;

  /// 本次跳转的目标位置（毫秒），`_seekBusy` 的收尾判据
  int _seekTargetMs = 0;

  /// 延迟显形：跳得近时 seek 几十毫秒就完成，转圈一闪反而刺眼
  Timer? _seekShowTimer;

  /// 轮询 position 是否已到达目标（只在跳转期间跑，结束即取消）
  Timer? _seekPoll;

  /// 播放器自己上报的缓冲状态（起播 / 跳转 / 网络等数据）。见 [_syncBuffering]。
  bool _buffering = false;

  /// 缓冲状态的 250ms 防抖计时器
  Timer? _bufferShowTimer;

  /// 画面中央是否该显示加载转圈。
  ///
  /// 两路信号取「或」：[_buffering] 是播放器说「我在等数据」，[_seekBusy] 是
  /// 「我们主动跳了，等画面」。后者用于播放器不老老实实上报缓冲的平台（fvp），
  /// 前者覆盖所有非跳转类的等待 —— 少任何一路都会留下「画面定住但没有任何
  /// 提示」的空档，那正是「软件是不是卡死了」的错觉来源。
  bool get _busyIndicator => _buffering || _seekBusy;

  /// seek 预览目标进度（0~1），用于 HUD 显示
  double _seekPreviewFraction = 0;

  /// 相对起点的偏移秒数（正=快进，负=快退），用于 HUD 显示
  double _seekDeltaSeconds = 0;

  double _seekBaseFraction = 0;
  double _seekStartDx = 0;
  double _seekTrackWidth = 0;

  /// 左右滑满整屏宽度对应的快进 / 快退秒数
  static const double _seekSpanSeconds = 120;

  // ---- 全屏长按加速 ----

  /// 长按加速进行中
  bool _longPressActive = false;

  /// 长按加速倍率，进入页面时从设置读一次，默认 2.0
  double _longPressRate = 2.0;

  // ---- 播放倍速 ----

  /// 当前播放倍速（1.0 = 原速）。
  ///
  /// 只在本次播放页会话内有效（不落库）：换集、重试会重新应用，离开播放页复位。
  /// 长按加速结束后也要回到这个速度，而不是固定回 1.0。
  double _speed = 1.0;

  /// 倍速面板是否展开
  bool _speedPanelOpen = false;

  /// 常见倍速档位。
  /// ExoPlayer 的 PlaybackParameters 支持任意正数，> 2.0 用跳帧实现且保持音调，
  /// 所以 2.5 / 3.0 也能正常放。
  static const List<double> _kSpeedOptions = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
    2.5,
    3.0,
  ];

  // ---- 双指上下滑调倍速（仅全屏） ----

  /// 双指每滑过这么远换一档（逻辑像素）。
  ///
  /// 换算成档位时取的是 `round`，所以实际每 40 像素左右就跳一档 ——
  /// 一个拇指宽的距离差不多够从原速滑到 2.0×，短屏上也滑得满全程。
  static const double _kSpeedGestureStep = 80.0;

  /// 当前按在屏幕上的手指：pointer id → 局部坐标。
  ///
  /// 两个用途：数手指数（≥2 才算双指手势）、算双指的平均纵向位置 ——
  /// 两根手指不可能完全同步，取平均比只盯第一根稳得多。
  final Map<int, Offset> _pointers = <int, Offset>{};

  /// 双指手势起始时的平均 Y（null = 手势未开始）
  double? _speedGestureStartY;

  /// 双指手势起始时的倍速档位下标
  int _speedGestureStartIndex = 2;

  /// 双指手势期间停留的档位下标，避免停在同档时反复 setState
  int _speedGestureIndex = 2;

  /// 双指手势是否进行中（控制倍速 HUD 显隐）
  bool _speedGestureActive = false;

  // ---- 全屏控制层自动隐藏 ----

  /// 控制层（进度条 + 按钮行）是否可见
  bool _controlsVisible = true;

  /// 自动隐藏计时器
  Timer? _hideTimer;

  /// 无操作多久后隐藏控制层
  static const Duration _controlsAutoHideDelay = Duration(seconds: 4);

  /// 全屏方向的手动覆盖。
  /// null = 跟随画面比例自动选（默认），true = 强制横屏，false = 强制竖屏。
  /// 只在本次全屏会话内有效，退出全屏或重新进入全屏时复位。
  bool? _forceLandscape;

  /// 上一次看到的视频尺寸，用于在尺寸变化时重建画面
  Size _lastVideoSize = Size.zero;

  /// 播放内核当前**真实**画面尺寸。
  ///
  /// `video_player` 只在第一帧上报一次宽高，同一个播放器里分辨率变了不会更新，
  /// 所以「16:9 片头广告接 9:16 正片」这类源会一直按广告比例布局、把正片拉横。
  /// 这里换成双通道：初帧比例做兜底，Android 侧 ExoPlayer 的
  /// `onVideoSizeChanged` 推送过来后以真实尺寸为准（见 services/video_size_watcher.dart）。
  Size? _liveSize;
  StreamSubscription<VideoSizeUpdate>? _sizeSub;

  // ---- 外挂字幕 ----

  /// 当前加载的字幕，null = 没开字幕。
  ///
  /// 只在内存里活一次：外挂字幕是按片源时间轴压的，换集后通用性没保证，
  /// 所以换集就清掉，免得「这集明明没字幕却冒出一堆乱码」。
  SubtitleTrack? _subtitle;

  /// 字幕偏移改动的重绘信号。
  ///
  /// 字幕层平时只听 `_controller`，暂停时它一动不动；而在暂停时对时间轴
  /// 正是最常用的场景，所以面板每改一次偏移就在这里 +1，逼字幕层重算一次。
  final ValueNotifier<int> _subtitleRev = ValueNotifier<int>(0);

  /// Android API 等级，仅用于诊断信息
  int _sdkInt = 0;

  VideoDetail? _detail;

  /// 详情请求是否还在进行中。
  /// 宽屏右栏要区分「还在加载」（转圈）和「拿不到详情」（提示一句），
  /// 否则源站不支持详情接口时会一直转圈。
  bool _detailLoading = true;

  List<PlayItem> _playList = <PlayItem>[];
  String _title = '';

  /// 全部线路与当前线路（聚合站一部片会有十几条线路，集数各不相同）。
  /// 只影响选集的取用范围，播放器本身不需要知道线路的存在。
  List<PlayLine> _lines = <PlayLine>[];
  int _lineIndex = 0;

  /// 当前正在播放的地址（切集后会变化，用于写入历史）。
  ///
  /// 这里存的一直是**源站给的原始地址**，不是解析后的一次性地址 ——
  /// 历史记录、选集匹配都靠它，存解析结果会导致下次从历史进来又拿旧链接。
  String _currentUrl = '';

  /// 真正交给播放器的地址。配了「播放解析接口」且当前集不是直链时，
  /// 它是过完解析接口换出来的 m3u8 / mp4；其余情况与 [_currentUrl] 相同。
  String _playUrl = '';

  /// 这一集的源站地址已配了解析接口，正在取播放地址
  bool _resolving = false;

  /// 最近一次失败是「解析接口没能给出地址」，不是视频本身播不了。
  /// 错误页据此换文案，并给出「跳过解析直接播放」的出口。
  bool _parseFailed = false;

  /// 本源的播放解析接口（空串 = 不需要解析），进页面时读一次
  late final String _parseApi;

  /// 当前是否已通知系统保持常亮，避免重复调用 setKeepScreenOn
  bool _awake = false;

  String get _recordKey => '${widget.siteKey}-${widget.videoId}';

  @override
  void initState() {
    super.initState();
    final config = context.read<AppState>().config;
    _aspect = PlayerAspects.byKey(
      config.playerAspect,
      customRatio: PlayerAspects.parseRatio(config.playerCustomAspect),
      customLabel: config.playerCustomAspect,
    );
    _scaleMode = PlayerScales.byKey(config.playerScale);
    _flip = config.playerFlip;
    _showSpeed = config.showSpeed;
    _longPressRate = config.playerLongPressRate;

    _title = widget.title;
    _currentUrl = widget.url;
    _playUrl = widget.url;
    _parseApi = context.read<AppState>().siteOf(widget.siteKey)?.parseApi ?? '';
    _controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.url),
      httpHeaders: _kPlayerHeaders,
    );
    _controller.addListener(_onControllerUpdate);
    // 需要解析时不能先 initialize：那个地址是网页，必然失败。走 _attach
    // 先换出直链再建控制器；不需要解析的常规路径保持同步，不多绕一次 await。
    if (ParseService.shouldParse(widget.url, _parseApi)) {
      _attach(widget.url, seekTo: widget.initialTime);
    } else {
      _initPlayer(gen: ++_playGen, seekTo: widget.initialTime);
    }
    _loadDetail();
    _loadSystemLevels();
    _pipChannel.setMethodCallHandler(_onPipCall);
    _windowChannel.setMethodCallHandler(_onWindowCall);
    // 播放进度不再按固定周期写盘。
    //
    // ⚠️ Windows 上 shared_preferences 的落盘是 `writeAsStringSync`（整份
    // preferences JSON 同步重写，见 shared_preferences_windows 的
    // `_writePreferences`），而且跑在 UI isolate 上。原先每 10 秒写一次历史，
    // 等于每 10 秒把 UI 线程按在地上几毫秒 —— 视频上就是「规律性一跳」，
    // 安卓侧写的是小文件、几乎无感，所以同一个源手机不卡。
    // 改成只在真正会离开当前进度的时机写：暂停 / 切集 / 退出页面（见
    // `_onControllerUpdate`、`_switchEpisode`、`dispose`），这里只留 60 秒
    // 兜底一次，防止长时间播放中途崩溃丢掉整集进度。
    _historyTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _updateHistory(),
    );
  }

  @override
  void dispose() {
    _pipChannel.setMethodCallHandler(null);
    _windowChannel.setMethodCallHandler(null);
    // 让所有在途换手（解析 / initialize）立刻作废：它们各自 await 回来时会
    // 发现代次变了而直接退出，不会再去碰已经销毁的控制器。
    _playGen++;
    _historyTimer?.cancel();
    _statsTimer?.cancel();
    _hideTimer?.cancel();
    _seekPoll?.cancel();
    _seekShowTimer?.cancel();
    _bufferShowTimer?.cancel();
    _updateHistory();
    // 兜底关闭常亮：避免播放中直接退出页面时监听器没机会把屏幕唤醒标志清掉
    if (_awake) {
      _awake = false;
      SystemControl.setKeepScreenOn(false);
    }
    _controller.removeListener(_onControllerUpdate);
    unawaited(_sizeSub?.cancel());
    _sizeSub = null;
    _controller.dispose();
    _subtitleRev.dispose();
    _pointers.clear();
    // ⚠️ 退出播放页必须把方向偏好**清空**（空列表 = 交还系统决定），
    // 而不是锁死 portraitUp——否则在平板上（系统横屏但 App 被锁竖屏）整个 App
    // 会被两侧黑边夹住、中间内容又矮又窄，离开播放页也回不来。
    SystemChrome.setPreferredOrientations([]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  /// 换一个播放地址：需要解析时先过解析接口，再重建控制器并初始化。
  ///
  /// 把「解析 → 建控制器 → initialize」这三步收在一处，首播与切集共用同一条
  /// 路径，免得切集漏了解析、变成「第一集能播、后面几集全黑」。
  Future<void> _attach(String rawUrl, {double seekTo = 0, int? gen}) async {
    final g = gen ?? ++_playGen;
    var target = rawUrl;
    if (ParseService.shouldParse(rawUrl, _parseApi)) {
      setState(() => _resolving = true);
      try {
        target = await ParseService.instance.resolve(
          parseApi: _parseApi,
          rawUrl: rawUrl,
        );
      } catch (e) {
        // 解析期间如果又被点走了，这次的结果已经没人要，别覆盖界面状态
        if (!mounted || g != _playGen) return;
        setState(() {
          _resolving = false;
          _hasError = true;
          _parseFailed = true;
          _lastError = e is ParseException ? e.reason : '$e';
        });
        return;
      }
      if (!mounted || g != _playGen) return;
      setState(() => _resolving = false);
    }

    _playUrl = target;
    // 先换引用、再释放旧的：万一此刻又来了新的换手，它拿到的是新实例，
    // 不会对同一个控制器 dispose 两次（那会把同一张纹理重复注销）。
    final previous = _controller;
    previous.removeListener(_onControllerUpdate);
    // 旧播放器马上要被释放：它的缓冲状态和跳转计时都作废，否则换集后
    // 转圈会带着上一集的 buffering 状态留在画面上。
    _endSeekBusy();
    _syncBuffering(false);
    // 旧播放器马上要被释放，先停掉它的尺寸订阅
    unawaited(_sizeSub?.cancel());
    _sizeSub = null;
    _controller = VideoPlayerController.networkUrl(
      Uri.parse(target),
      httpHeaders: _kPlayerHeaders,
    );
    _controller.addListener(_onControllerUpdate);
    await previous.dispose();
    if (!mounted || g != _playGen) return;
    await _initPlayer(gen: g, seekTo: seekTo);
  }

  /// 解析失败后的兜底：不管解析接口，把源站给的地址直接交给播放器。
  ///
  /// 少数源其实两种地址混着给（点进去才发现这一集本来就是 m3u8），
  /// 有这条出口就不至于被一个配错的解析接口彻底卡死。
  Future<void> _playWithoutParse() async {
    final g = ++_playGen;
    setState(() {
      _hasError = false;
      _parseFailed = false;
      _initialized = false;
      _lastError = null;
    });
    _playUrl = _currentUrl;
    final previous = _controller;
    previous.removeListener(_onControllerUpdate);
    // 旧播放器马上要被释放，先停掉它的尺寸订阅
    unawaited(_sizeSub?.cancel());
    _sizeSub = null;
    _controller = VideoPlayerController.networkUrl(
      Uri.parse(_currentUrl),
      httpHeaders: _kPlayerHeaders,
    );
    _controller.addListener(_onControllerUpdate);
    await previous.dispose();
    if (!mounted || g != _playGen) return;
    await _initPlayer(gen: g);
  }

  /// 解析失败后重来一次（接口偶发抽风时不用退出重进）
  Future<void> _retryParse() async {
    setState(() {
      _hasError = false;
      _parseFailed = false;
      _initialized = false;
      _lastError = null;
    });
    await _attach(_currentUrl);
  }

  Future<void> _initPlayer({int? gen, double seekTo = 0}) async {
    final g = gen ?? ++_playGen;
    // 换集 / 换线路：上一个播放器的真实尺寸作废，等新播放器报上来；
    // 否则新片会先按旧片的比例闪一下
    unawaited(_sizeSub?.cancel());
    _sizeSub = null;
    _liveSize = null;
    // 固定在本地变量上：initialize 期间 _controller 可能已经被换走，
    // 后面每一步都必须作用在**自己这一个**控制器上。
    final ctrl = _controller;
    try {
      await ctrl.initialize();
      // 初始化期间被换集 / 退出页面：这个控制器已经不代表当前画面，
      // 立刻收手（不 setSpeed / 不 play，更不 setState），收尾由新的那次负责。
      if (!mounted || g != _playGen || !identical(ctrl, _controller)) return;
      // 拿到播放器实例就开始听分辨率变化（片头广告接正片时比例会变）
      _watchVideoSize(ctrl);
      // 新控制器的倍速恒为 1.0：换集 / 重试后要重新应用当前选中的倍速
      if (_speed != 1.0) await ctrl.setPlaybackSpeed(_speed);
      if (seekTo > 0) {
        await ctrl.seekTo(Duration(seconds: seekTo.floor()));
      }
      await ctrl.play();
      if (!mounted || g != _playGen || !identical(ctrl, _controller)) return;
      setState(() => _initialized = true);
      // 换集后视频自身的比例可能变了，全屏中要跟着重新选横竖屏
      if (_fullscreen) await _applyFullscreenOrientation();
    } catch (e) {
      // 被顶掉的这次初始化失败属正常现象（播放器已按序销毁），不要报到界面上
      if (!mounted || g != _playGen) return;
      _lastError = e.toString();
      setState(() => _hasError = true);
      // 暴露真实报错，便于定位是 403 / mime / codec 哪种（之前被 catch(_) 吞掉）
      debugPrint('[PlayPage] 内置播放器初始化失败: $e');
    }
  }

  /// 订阅这个播放器实例的「真实画面尺寸」推送。
  ///
  /// 同一路流中途换片源（片头广告 16:9 → 正片 9:16）时，ExoPlayer 会报新的宽高，
  /// 这里立刻改布局比例，正片就不会再被广告的比例拉伸；
  /// 全屏且没手动指定比例时，顺带把屏幕也转到匹配的方向。
  void _watchVideoSize(VideoPlayerController controller) {
    // playerId 在 video_player 里被标了 @visibleForTesting（其实一直是公共字段），
    // 这里需要它和 Android 侧的播放器实例对上号，只能忽略这条 lint。
    // ignore: invalid_use_of_visible_for_testing_member
    final playerId = controller.playerId;
    if (playerId <= 0) return;
    unawaited(_sizeSub?.cancel());
    final watched = controller;
    _sizeSub = VideoSizeWatcher.watch(playerId).listen((update) {
      // 换集后旧订阅可能还没取消完，来晚了就丢掉
      if (!mounted || !identical(watched, _controller)) return;
      final previous = _liveSize;
      final size = Size(update.width.toDouble(), update.height.toDouble());
      final changedShape = previous == null ||
          (previous.aspectRatio - size.aspectRatio).abs() >= 0.02;
      setState(() => _liveSize = size);
      if (changedShape &&
          _aspect.ratio == null &&
          _fullscreen &&
          _forceLandscape == null) {
        unawaited(_applyFullscreenOrientation());
      }
      if (changedShape && _inPip) {
        // 小窗里换片源：让系统重排小窗比例（横的广告 → 竖的正片），
        // 否则正片会被塞进 16:9 的小窗，左右各留一条黑边。
        unawaited(_updatePipAspect());
      }
    });
  }

  /// 画中画里画面比例变了：请系统按新比例重排小窗。
  ///
  /// 只有安卓侧实现了 `updatePipAspect`；桌面端的 PiP 是真实窗口，形状在进入时
  /// 就定下来了，通道返回空实现，这里静默忽略即可。
  Future<void> _updatePipAspect() async {
    try {
      await _pipChannel.invokeMethod<bool>(
        'updatePipAspect',
        {'aspect': _displayAspectRatio},
      );
    } catch (_) {
      // 老系统 / 桌面端不支持动态改比例：保持进入小窗时的形状
    }
  }

  /// 读一次系统亮度 / 音量，作为手势滑动的起点
  Future<void> _loadSystemLevels() async {
    final brightness = await SystemControl.brightness();
    final volume = await SystemControl.volume();
    final sdkInt = await SystemControl.androidSdkInt();
    if (!mounted) return;
    setState(() {
      _brightness = brightness;
      _volume = volume;
      _sdkInt = sdkInt;
    });
  }

  void _togglePlay() {
    final value = _controller.value;
    if (value.isPlaying) {
      _controller.pause();
      // 用户主动暂停：这是最干净的落盘时机，进度不该等到退出页面才记
      unawaited(_updateHistory());
    } else {
      _controller.play();
    }
    setState(() {});
  }

  void _onControllerUpdate() {
    if (!mounted) return;
    // 播放状态变化时保持/放开屏幕常亮（播放中不熄屏，暂停/结束即恢复）
    final playing = _controller.value.isPlaying;
    if (playing != _awake) {
      _awake = playing;
      SystemControl.setKeepScreenOn(playing);
      // 只在「播完」这种明确的终点落一次进度。
      // 不能拿「isPlaying 变 false」当写盘信号：fvp 在缓冲/卡顿时 isPlaying
      // 会短暂抖动，写盘本身又会阻塞 UI，正好形成「越卡越写、越写越卡」的循环。
      // 用户手动暂停走 _togglePlay，那里已经写过。
      if (!playing && _controller.value.isCompleted) {
        unawaited(_updateHistory());
      }
    }
    // 播放中出错时刷新一次
    if (_controller.value.hasError && !_hasError) {
      _lastError = _controller.value.errorDescription;
      setState(() => _hasError = true);
      return;
    }
    // 视频尺寸可能变化（切清晰度、换集、播放器补正旋转方向），
    // 画面区域是按尺寸算出来布局的，必须跟着重建，否则会用旧比例渲染新画面
    final size = _controller.value.size;
    if (size != _lastVideoSize) {
      _lastVideoSize = size;
      setState(() {});
    }
    _syncBuffering(_controller.value.isBuffering);
  }

  /// 跟随播放器上报的缓冲状态。
  ///
  /// 这是「画面中央转圈」的**主信号**：跳转、起播、网络等数据都会置位。
  /// 只靠「我们主动 seek 过」是不够的 —— 安卓的 video_player 在 seekTo 之后
  /// 会立刻把 position 报成目标值（乐观更新），按位置判断等于刚显示就收起，
  /// 用户看到的还是一副定住的画面。缓冲状态才是播放器自己说的实话。
  ///
  /// 置位时留 250ms 防抖：正常播放时个别事件会让它抖一下，真等数据才该转圈。
  void _syncBuffering(bool buffering) {
    if (buffering) {
      if (_buffering || _bufferShowTimer != null) return;
      _bufferShowTimer = Timer(const Duration(milliseconds: 250), () {
        _bufferShowTimer = null;
        if (!mounted || !_controller.value.isBuffering) return;
        setState(() => _buffering = true);
      });
      return;
    }
    _bufferShowTimer?.cancel();
    _bufferShowTimer = null;
    if (_buffering && mounted) setState(() => _buffering = false);
  }

  Future<void> _loadDetail() async {
    final site = context.read<AppState>().siteOf(widget.siteKey);
    if (site == null) {
      if (mounted) setState(() => _detailLoading = false);
      return;
    }
    final detail = await HttpService.instance.fetchDetail(site, widget.videoId);
    if (!mounted) return;
    if (detail == null) {
      // 源站不支持详情接口 / 请求失败：右栏显示一句提示，而不是一直转圈
      setState(() => _detailLoading = false);
      return;
    }
    // 详情接口一次就把所有线路给全了，这里只决定默认用哪条
    final lines = detail.lines;
    var lineIndex =
        lines.isEmpty ? 0 : widget.initialLine.clamp(0, lines.length - 1);
    // 从历史 / 收藏直接进来时带着上次播的具体地址：按地址反查它属于哪条线路。
    // 否则默认停在第一条，选集里一个都不高亮，看着像串台了。
    if (widget.url.isNotEmpty) {
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].items.any((raw) => raw.contains(widget.url))) {
          lineIndex = i;
          break;
        }
      }
    }
    final list = _buildPlayList(
      detail,
      lines.isEmpty ? detail.m3u8List : lines[lineIndex].items,
    );
    setState(() {
      _detail = detail;
      _lines = lines;
      _lineIndex = lineIndex;
      _playList = list;
      _detailLoading = false;
    });

    // 不论是详情页进来还是从其他地方（如历史分栏）直接进来，开始播放都刷新历史 ts
    final state = context.read<AppState>();
    await state.touchHistory(RecordItem(
      key: _recordKey,
      label: _title.isEmpty ? detail.name : _title,
      url: _currentUrl,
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

  /// 把一条线路的选集（每项「集名$地址」）解析成可播放项。
  ///
  /// 与详情页同一套规则：优先用源站集名（综艺常是日期 / `第1期上`），
  /// 只有单片时才退回影片名。
  List<PlayItem> _buildPlayList(VideoDetail detail, List<String> items) {
    final list = <PlayItem>[];
    var num = 1;
    for (final raw in items) {
      final parts = raw.split('\$');
      final label = items.length > 1
          ? PlayItem.labelFrom(parts.length > 1 ? parts.first : '', num)
          : detail.name;
      String pick;
      if (parts.length > 1) {
        final m3u8 =
            parts.where((x) => x.contains('.m3u8') && x.startsWith('http'));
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
      list.add(PlayItem(
        index: raw,
        value: pick,
        label: label,
        siteKey: widget.siteKey,
        videoId: widget.videoId,
      ));
      num++;
    }
    return list;
  }

  Future<void> _toggleStar() async {
    final state = context.read<AppState>();
    // 以 AppState 中的权威状态为准，不信任本页缓存的 _starred：
    // 从详情页收藏后返回，本地状态可能过期，导致对已存在的收藏重复 add/remove。
    final starred = state.isStarred(_recordKey);
    final detail = _detail;
    final hist = state.historyOf(_recordKey);
    // 优先用已加载的详情；详情还没回来（如刚从历史记录进入、网络慢/失败）时，
    // 退而从历史记录取元数据，再退而用标题/地址兜底 —— 这样「点收藏」绝不会
    // 因为 _detail 为 null 而静默失败（修复「从历史进入偶尔收藏不了」）。
    // 顺手把当前正在播的集名 / 地址存进收藏：以前只存元数据，收藏条目
    // 没有 url，「外部播放」还得跳回详情页选集。
    final first = _playList.isNotEmpty ? _playList.first : null;
    final item = detail != null
        ? RecordItem(
            key: _recordKey,
            label: _title.isNotEmpty ? _title : (first?.label ?? ''),
            url: _currentUrl.isNotEmpty ? _currentUrl : (first?.value ?? ''),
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
          )
        : RecordItem(
            key: _recordKey,
            label: _title.isEmpty ? (hist?.name ?? '') : _title,
            url: _currentUrl,
            id: hist?.id ?? '',
            tid: hist?.tid ?? '',
            name: hist?.name.isNotEmpty == true ? hist!.name : _title,
            type: hist?.type ?? '',
            pic: hist?.pic ?? '',
            lang: hist?.lang ?? '',
            area: hist?.area ?? '',
            year: hist?.year ?? '',
            note: hist?.note ?? '',
            actor: hist?.actor ?? '',
            director: hist?.director ?? '',
            des: hist?.des ?? '',
            last: hist?.last ?? '',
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

  /// 原生侧回传：
  /// - `onPipModeChanged`：进入 / 退出 PiP 时切换 [_inPip]，驱动 build 隐藏 /
  ///   恢复全部 Flutter UI，使 PiP 窗口里只剩纯播放画面。
  /// - `onPipExitRequested`：用户点了小窗标题栏的 X（或 Alt+F4）——原生侧不再
  ///   自己动窗口，而是交给 Dart 走 [_exitPip]，这样才能在改窗口前先摘掉视频纹理。
  Future<dynamic> _onPipCall(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'onPipModeChanged') {
      setState(() => _inPip = call.arguments == true);
    } else if (call.method == 'onPipExitRequested') {
      await _exitPip();
    }
    return;
  }

  /// 桌面端窗口通道回传：`onFullscreenExitRequested` = 用户在全屏下点了标题栏 X /
  /// Alt+F4，原生侧请求 Dart 来退出全屏（同理，改窗口必须由 Dart 发起）。
  Future<dynamic> _onWindowCall(MethodCall call) async {
    if (call.method == 'onFullscreenExitRequested' && mounted) {
      await _toggleNativeFullscreen();
    }
    return;
  }

  /// 桌面端改窗口形状（全屏 / 画中画）前的过渡：把视频纹理从控件树里摘掉。
  ///
  /// ⚠️ Windows 上 fvp 走的是 D3D11 共享纹理输出（见 fvp 的 `TexturePlayer`）：
  /// 视频正在出帧时改变窗口尺寸，引擎重建渲染表面会和插件的纹理回调相互等待，
  /// 把 UI 线程锁死（表现就是「整个程序无响应」）。这里先摘掉 `Texture`
  /// （引擎不再取纹理）并等两帧确认生效，再改窗口，改完立刻挂回来。
  /// 播放不中断（画面黑一瞬），音频继续。
  Future<void> _detachVideoForWindowChange() async {
    if (!mounted || !_isDesktop) return;
    setState(() => _windowSwitching = true);
    // 等两帧 + 一点余量，确保「不画纹理」那一帧已经真正提交出去。
    await WidgetsBinding.instance.endOfFrame;
    await WidgetsBinding.instance.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 60));
  }

  void _reattachVideoAfterWindowChange() {
    if (!_windowSwitching) return;
    if (mounted) {
      setState(() => _windowSwitching = false);
    } else {
      _windowSwitching = false;
    }
  }

  /// 统一的「桌面端改窗口形状」包装：先摘掉视频纹理 → 执行改窗口 → 等变更真正
  /// 落地 → 再把纹理挂回来。整个窗口变更期间引擎都不会去取 fvp 的 D3D 共享纹理。
  Future<void> _withVideoDetached(Future<void> Function() change) async {
    await _detachVideoForWindowChange();
    try {
      await change();
      // 原生侧改窗口是 PostMessage 到消息循环里执行的，invokeMethod 返回时还没落地，
      // 这里等一小会让它完成后再恢复取纹理。
      await Future<void>.delayed(const Duration(milliseconds: 250));
    } finally {
      _reattachVideoAfterWindowChange();
    }
  }

  /// 进入系统级画中画（安卓 8+）：视频缩进系统 PiP 角落，切到其他 App 也继续播。
  /// 不支持时提示用户。
  Future<void> _enterPip() async {
    if (_fullscreen || _nativeFullscreen) {
      // SystemChrome 的沉浸模式 / 方向锁对桌面没有实现，只在移动端调，
      // 免得在桌面上产生一堆 MissingPluginException。
      if (!_isDesktop) {
        SystemChrome.setPreferredOrientations([]);
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      }
      _fullscreen = false;
      // 进入画中画与「原生全屏」互斥：原生侧 EnterPip 会同时复位窗口全屏状态，
      // 这里同步清掉 Dart 标志，避免按钮状态与实际不一致。
      _nativeFullscreen = false;
      if (mounted) setState(() {});
    }
    await _withVideoDetached(() async {
      try {
        // 与安卓端 MainActivity 的 'com.zy.player/pip' 通道对应；把**实际显示比例**
        // （_displayAspectRatio，已含用户手动设置的比例 + 交换宽高）带过去，
        // 让 PiP 窗口形状贴合画面，避免「手动设了 9:16 但小窗还按 16:9 留黑边」。
        //
        // 返回值两平台不一样：安卓回状态字符串（ok / rejected / unsupported /
        // error），Windows 的模拟小窗回布尔 true。所以这里按 dynamic 收，
        // 再分开判断——以前一律当 bool 处理，安卓回 false 时通通报「系统不支持」，
        // 把「暂时进不去」也误报成设备不支持，看不出真实原因。
        final res = await _pipChannel.invokeMethod<dynamic>(
          'enterPip',
          {'aspect': _displayAspectRatio},
        );
        if (!mounted || res == true || res == 'ok') return;
        if (res == 'unsupported') {
          showToast(context, '当前系统版本不支持画中画（需要安卓 8.0 以上）',
              success: false);
        } else if (res == 'rejected') {
          showToast(context, '暂时没能进入画中画，回到播放页后再点一次', success: false);
        } else {
          showToast(context, '进入画中画失败，请重试', success: false);
        }
      } catch (_) {
        if (mounted) showToast(context, '进入画中画失败，请重试', success: false);
      }
    });
  }

  /// 退出桌面端「模拟画中画」：还原主窗尺寸/位置/取消置顶。
  /// Android 端走系统原生 PiP，由系统管理退出，此处调用会被忽略（NotImplemented）。
  Future<void> _exitPip() async {
    if (_windowChangeBusy) return;
    _windowChangeBusy = true;
    try {
      await _withVideoDetached(() async {
        try {
          await _pipChannel.invokeMethod('exitPip');
        } catch (_) {}
      });
    } finally {
      _windowChangeBusy = false;
    }
  }

  /// 桌面端小窗（模拟画中画）改成**无边框**后没有标题栏，也就没有原生可拖动的
  /// 区域，而且鼠标消息是由 Flutter 子视图接收的 —— 所以在 Flutter 侧一检测到
  /// 开始拖拽，就把「移动窗口」交还给系统的窗口移动循环（原生执行
  /// ReleaseCapture + WM_NCLBUTTONDOWN/HTCAPTION），原生会一直阻塞到用户松开鼠标，
  /// 因此这里 await 只是等它结束，不会卡住 UI 线程。
  Future<void> _startPipDrag() async {
    try {
      await _pipChannel.invokeMethod('startDrag');
    } catch (_) {}
  }

  /// 桌面端「真正窗口全屏」：把应用窗口铺满整个显示器（无边框、盖住任务栏）。
  /// 进入时一并打开「填满」(_fullscreen=true) 让视频铺满；退出时还原窗口并关闭填满。
  /// Android/iOS 无此通道，调用会被忽略（NotImplemented）。
  Future<void> _toggleNativeFullscreen() async {
    // 防重入：退出全屏时用户可能连点。
    if (_windowChangeBusy) return;
    _windowChangeBusy = true;
    try {
      await _withVideoDetached(() async {
        try {
          if (_nativeFullscreen) {
            await _windowChannel.invokeMethod('exitFullscreen');
            _nativeFullscreen = false;
            if (mounted) setState(() => _fullscreen = false);
          } else {
            await _windowChannel.invokeMethod('enterFullscreen');
            _nativeFullscreen = true;
            if (mounted) {
              // 进全屏时把控制层亮出来，保证「退出全屏」按钮一定可见可点——否则
              // 若点进全屏前控制层刚好是收起的，全屏里会像「卡住」一样没有出口。
              setState(() {
                _fullscreen = true;
                _controlsVisible = true;
              });
              _hideTimer?.cancel();
              _scheduleHideControls();
            }
          }
        } catch (_) {}
      });
    } finally {
      _windowChangeBusy = false;
    }
  }

  /// 记录一次播放进度。
  ///
  /// 调用点都挑在「不会打断画面」的时机（暂停 / 切集 / 退出页面 / 60 秒兜底）：
  /// Windows 的落盘是同步 IO，按周期写会出现规律性掉帧。
  /// 直接写库而不触发通知：播放中的界面不需要重绘，历史页进入时会重新读库。
  Future<void> _updateHistory() async {
    final detail = _detail;
    if (detail == null || !_controller.value.isInitialized) return;
    final exist = context.read<AppState>().historyOf(_recordKey);
    if (exist == null) return;
    final position = _controller.value.position;
    final duration = _controller.value.duration;
    await ZyDatabase.instance.update(
      DbNames.history,
      exist
          .copyWithRecord(
            label: _title.isEmpty ? detail.name : _title,
            url: _currentUrl,
            currentTime: position.inMilliseconds / 1000,
            duration: duration.inMilliseconds / 1000,
          )
          .toJson(),
    );
  }

  Future<void> _switchEpisode(PlayItem item) async {
    // 先把**当前这一集**的进度落盘：下面 setState 会立刻把 _title / _currentUrl
    // 换成新集，写盘时机再晚一点就会把旧集的位置记到新集名字上。
    await _updateHistory();
    setState(() {
      _initialized = false;
      _hasError = false;
      _parseFailed = false;
      _resolving = false;
      _lastError = null;
      _title = item.label;
      _currentUrl = item.value;
      // 字幕是按单集时间轴压的，换集必须清掉，否则会把上一集的台词
      // 显示在新一集上；换线路也走这里，同样适用
      _subtitle = null;
      // 新控制器默认速度 1.0，长按加速标记复位，避免卡在加速态
      _longPressActive = false;
      _seekActive = false;
      // 双指手势也一并复位：换集时若手指还没松，档位基准会错位
      _speedGestureActive = false;
      _speedGestureStartY = null;
      _pointers.clear();
    });
    await _controller.pause();
    // 逐集过解析接口：同一个源里各集的地址形态可能不一样（直链 / 网页混排）
    await _attach(item.value);
  }

  /// 切换播放线路：尽量停在同一集，名字对不上就按原位置就近取。
  ///
  /// 不做同集对齐的话体验很别扭：从「量子 第20集」切到只有 19 集的线路会直接
  /// 掉回第 1 集；按集名对齐能命中绝大多数同构线路，剩下的按位置兜底。
  Future<void> _switchLine(int index) async {
    final detail = _detail;
    if (detail == null || index == _lineIndex) return;
    if (index < 0 || index >= _lines.length) return;
    final list = _buildPlayList(detail, _lines[index].items);
    if (list.isEmpty) {
      showToast(context, '这条线路没有可播放的地址', success: false);
      return;
    }
    final oldLabel = _title;
    final oldPos = _playList.indexWhere((e) => e.value == _currentUrl);
    PlayItem? target;
    if (oldLabel.isNotEmpty) {
      for (final item in list) {
        if (item.label == oldLabel) {
          target = item;
          break;
        }
      }
    }
    target ??= list[oldPos < 0 ? 0 : oldPos.clamp(0, list.length - 1)];
    final lineName = _lines[index].name;
    setState(() {
      _lineIndex = index;
      _playList = list;
    });
    showToast(context, '已切到「$lineName」');
    await _switchEpisode(target);
  }

  /// 内置播放失败时的一键兜底：把当前地址交给外部播放器（与外部播放入口同一逻辑）。
  ///
  /// 优先给**解析后**的地址：解析成功却播放失败时，外部播放器拿直链还有救；
  /// 拿原始网页地址出去则必然放不了。
  Future<void> _openExternalFromError() async {
    final config = context.read<AppState>().config;
    final status = await SystemControl.openWithExternalPlayer(
      url: _playUrl.isNotEmpty ? _playUrl : _currentUrl,
      title: _title.isNotEmpty ? _title : (_detail?.name ?? ''),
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
        break;
    }
  }

  /// 打开在线字幕面板：搜索、下载、加载，以及已加载字幕的时间轴微调。
  Future<void> _openSubtitleSheet() async {
    final cfg = context.read<AppState>().config;
    final pick = await showSubtitleSearchSheet(
      context: context,
      // 用片名而不是集名搜索：「庆余年」比「庆余年 第01集」命中率高得多
      title: _detail?.name ?? widget.title,
      initialSource: cfg.subtitleSource == 'opensubtitles'
          ? SubtitleSource.openSubtitles
          : SubtitleSource.xunlei,
      initialLanguage: cfg.subtitleLanguage,
      current: _subtitle,
      // 面板里改一次偏移就戳一下，暂停状态下画面也能立刻对齐
      onOffsetChanged: () => _subtitleRev.value++,
    );
    // null = 点了面板外面取消。偏移可能已经在面板里调过，那是实时生效的，
    // 这里不用再做什么。
    if (!mounted || pick == null) return;
    setState(() => _subtitle = pick.track);
    if (!mounted) return;
    showToast(context, pick.track == null ? '已关闭字幕' : '字幕已加载');
  }

  /// 画面上的字幕层。
  ///
  /// 同时监听控制器与 [_subtitleRev]：前者让字幕跟着进度走（约 100ms 一次），
  /// 后者负责暂停时调整偏移后的即时重画。只有这一小块重建，不会带着整个
  /// 播放页每帧刷新。
  Widget _buildSubtitleLayer(Size area) {
    final track = _subtitle;
    if (track == null || track.isEmpty) return const SizedBox.shrink();
    final fontSize = _subtitleFontSize(area);
    return AnimatedBuilder(
      animation: Listenable.merge([_controller, _subtitleRev]),
      builder: (context, _) {
        final cue = track.cueAt(_controller.value.position.inMilliseconds);
        if (cue == null) return const SizedBox.shrink();
        return IgnorePointer(
          child: Align(
            // 略靠下但留余量：全屏时正好压在控制层上方，不挡进度条
            alignment: const Alignment(0, 0.82),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // 描边层：纯白字压在浅色画面上会糊掉，加一圈黑边
                  _subtitleText(cue.text, fontSize, outlined: true),
                  _subtitleText(cue.text, fontSize, outlined: false),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _subtitleText(String text, double fontSize, {required bool outlined}) {
    return Text(
      text,
      textAlign: TextAlign.center,
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: fontSize,
        height: 1.28,
        fontWeight: FontWeight.w600,
        color: outlined ? null : Colors.white,
        foreground: outlined
            ? (Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = fontSize * 0.16
              ..strokeJoin = StrokeJoin.round
              ..color = Colors.black)
            : null,
      ),
    );
  }

  /// 字幕字号按**画面短边**换算：横屏全屏、竖屏小窗、半屏右栏都协调。
  /// 档位来自设置页（小 / 标准 / 大 / 特大）。
  double _subtitleFontSize(Size area) {
    const fractions = [0.032, 0.040, 0.048, 0.058];
    final level = context.read<AppState>().config.subtitleSize.clamp(0, 3);
    final shortSide = area.isEmpty ? 360.0 : area.shortestSide;
    return (shortSide * fractions[level]).clamp(11.0, 42.0);
  }

  void _showEpisodePicker() {
    // 弹窗自己维护一份「正在看哪条线路」，切线路时只重建弹窗里的网格，
    // 不必先把面板关掉再打开（那样看着像闪了一下）
    var lineIdx = _lineIndex;
    var list = _playList;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setSheet) {
            // 同详情页：只有综艺那种长集名才需要两行高度
            final hasLongLabel = list.any((e) => e.label.runes.length > 5);
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text('选择集数',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                  if (_lines.length > 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                      child: _buildLineWrap(
                        current: lineIdx,
                        onTap: (i) => setSheet(() {
                          lineIdx = i;
                          list = _buildPlayList(_detail!, _lines[i].items);
                        }),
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
                      itemCount: list.length,
                      itemBuilder: (context, index) {
                        final item = list[index];
                        return OutlinedButton(
                          onPressed: () {
                            Navigator.of(context).pop();
                            _pickEpisode(item, lineIdx);
                          },
                          style: OutlinedButton.styleFrom(
                            padding:
                                const EdgeInsets.symmetric(horizontal: 4),
                          ),
                          child: Text(
                            item.label,
                            maxLines: hasLongLabel ? 2 : 1,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(fontSize: 11.5, height: 1.2),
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
      },
    );
  }

  /// 弹窗里挑完集（可能同时换了线路）：先把线路落到页面状态，再走普通切集
  void _pickEpisode(PlayItem item, int lineIdx) {
    final detail = _detail;
    if (detail != null &&
        lineIdx != _lineIndex &&
        lineIdx >= 0 &&
        lineIdx < _lines.length) {
      setState(() {
        _lineIndex = lineIdx;
        _playList = _buildPlayList(detail, _lines[lineIdx].items);
      });
    }
    _switchEpisode(item);
  }

  /// 线路选择条（右栏 / 选集弹窗共用）：一行可换行的 chip。
  Widget _buildLineWrap({
    required int current,
    required ValueChanged<int> onTap,
  }) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < _lines.length; i++)
          _buildLineChip(
            index: i,
            selected: i == current,
            onTap: () => onTap(i),
          ),
      ],
    );
  }

  Widget _buildLineChip({
    required int index,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final line = _lines[index];
    return InkWell(
      onTap: selected ? null : onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        constraints: const BoxConstraints(minWidth: 44, maxWidth: 140),
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? _accent : Colors.transparent,
          border: Border.all(color: selected ? _accent : _borderColor),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          '${line.name} ${line.length}集',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? Colors.white : _fg,
          ),
        ),
      ),
    );
  }

  /// 播放下一集：在当前播放列表里找「正在播放这一集」的下一项，找不到（已是最后一集
  /// 或列表不足两集）就不动。当前集用播放地址匹配，切集后 _currentUrl 已更新。
  void _playNextEpisode() {
    if (_playList.length < 2) return;
    final idx = _playList.indexWhere((e) => e.value == _currentUrl);
    if (idx < 0 || idx >= _playList.length - 1) return;
    _switchEpisode(_playList[idx + 1]);
  }

  // --------------------------------------------------------------------------
  // 全屏：控制层自动隐藏 + 实时网速
  // --------------------------------------------------------------------------

  /// 重新计时：[_controlsAutoHideDelay] 之后把控制层藏起来。
  ///
  /// 面板（画面 / 倍速）展开时先不藏，过一会儿再试 —— 否则用户刚点开
  /// 面板就被收走，手感很怪。
  void _scheduleHideControls() {
    _hideTimer?.cancel();
    _hideTimer = Timer(_controlsAutoHideDelay, () {
      if (!mounted || !_fullscreen) return;
      if (_screenPanelOpen || _speedPanelOpen) {
        _scheduleHideControls();
        return;
      }
      setState(() => _controlsVisible = false);
    });
  }

  /// 显示控制层并重新计时
  void _showControls() {
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    _scheduleHideControls();
  }

  /// 单击画面：可见 → 立刻收起；已收起 → 显示并计时
  void _toggleControls() {
    if (_controlsVisible) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  /// 开始 / 停止网速轮询。
  ///
  /// 每秒问一次插件（ExoPlayer 的带宽计本来就是按 chunk 更新的，问得再勤也没用）。
  /// 只在「全屏 + 设置里打开了开关」时跑，其余时候完全停掉。
  void _syncStatsPolling() {
    final shouldPoll = _fullscreen && _showSpeed;
    if (shouldPoll) {
      _statsTimer?.cancel();
      _refreshNetStats();
      _statsTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _refreshNetStats(),
      );
      return;
    }
    _statsTimer?.cancel();
    _statsTimer = null;
    if (_netStats != null) setState(() => _netStats = null);
  }

  Future<void> _refreshNetStats() async {
    // playerId 被 video_player 标成 @visibleForTesting，但这是拿到插件侧播放器实例的
    // 唯一途径 —— 侧信道要靠它定位 ExoPlayer。读取一个 int 字段，没有副作用。
    // ignore: invalid_use_of_visible_for_testing_member
    final stats = await VideoNetworkStats.get(_controller.playerId);
    if (!mounted || !_fullscreen || !_showSpeed) return;
    setState(() => _netStats = stats);
  }

  Future<void> _toggleFullscreen() async {
    // 桌面端：若处于原生窗口全屏，优先退出窗口全屏（连带退出「填满」），
    // 让现有「全屏/填满」按钮与新增的「窗口全屏」按钮互斥、状态一致。
    if (_nativeFullscreen) {
      await _toggleNativeFullscreen();
      return;
    }
    // 退出 / 进入全屏前，若正在长按加速，先恢复当前倍速，避免状态卡住
    if (_longPressActive) {
      _controller.setPlaybackSpeed(_speed);
    }
    if (_fullscreen) {
      // 退出全屏：同样把方向偏好清空，交还系统决定（不要在平板上把 App 锁成竖屏条）。
      // 非全屏的竖屏播放页布局本身靠 LayoutBuilder 自适应，不需要锁方向。
      await SystemChrome.setPreferredOrientations([]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } else {
      // 方向跟着画面比例走，而不是一律横屏
      await _applyFullscreenOrientation();
    }
    if (mounted) {
      setState(() {
        _fullscreen = !_fullscreen;
        // 每次进入/退出全屏都回到「跟随比例」，避免上次的手动旋转粘到下个视频
        _forceLandscape = null;
        // 切换横竖屏后画面区域尺寸会变，收起面板避免遮挡
        _screenPanelOpen = false;
        _speedPanelOpen = false;
        // 进全屏先把控制层亮出来，几秒后再自动收
        _controlsVisible = true;
        // 手势状态复位（长按 / 滑动 seek / 双指倍速只在全屏内有效）
        _longPressActive = false;
        _seekActive = false;
        _gestureActive = false;
        _speedGestureActive = false;
        _speedGestureStartY = null;
        // 手指可能还按着就切了屏，残留的指针会让下一轮手势算错基准
        _pointers.clear();
      });
      _hideTimer?.cancel();
      if (_fullscreen) _scheduleHideControls();
      _syncStatsPolling();
    }
  }

  /// 当前画面是不是横版（宽 >= 高）。
  /// 依赖的是「实际显示比例」，即选了固定比例用固定比例，选「自适应」用视频原始比例。
  bool get _isLandscapeRatio => _displayAspectRatio >= 1.0;

  /// 当前全屏方向：被手动旋转过就听手动的，否则按画面比例推。
  bool get _landscapeNow => _forceLandscape ?? _isLandscapeRatio;

  /// 按当前画面比例决定全屏方向并进入沉浸式：
  /// 横版（16:9 / 21:9 / 1:1）→ 横屏；竖版（9:16 / 3:4）→ 保持竖屏。
  /// 用户点过旋转按钮后以手动值为准。
  Future<void> _applyFullscreenOrientation() async {
    if (_landscapeNow) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  /// 全屏里的「旋转」按钮：把屏幕方向翻到另一侧。
  ///
  /// 判定基准取 [_landscapeNow] 而不是原始比例，所以点一下必定切到反面；
  /// 切完之后 `_forceLandscape` 会被记住，后续换集 / 调比例不会把方向抢回去。
  Future<void> _rotateFullscreen() async {
    _forceLandscape = !_landscapeNow;
    await _applyFullscreenOrientation();
    if (!mounted) return;
    setState(() {
      _screenPanelOpen = false;
    });
  }

  // --------------------------------------------------------------------------
  // 画面比例 / 大小
  // --------------------------------------------------------------------------

  void _selectAspect(AspectOption option) {
    setState(() => _aspect = option);
    context.read<AppState>().setPlayerAspect(option.key);
    // 全屏中换比例，方向可能要从横屏切回竖屏（9:16）或反之
    if (_fullscreen) _applyFullscreenOrientation();
  }

  /// 应用用户自定义的比例。[raw] 形如 `21:9`，同时记住原文以便下次沿用。
  void _applyCustomAspect(String raw) {
    final ratio = PlayerAspects.parseRatio(raw);
    if (ratio == null) return;
    final option = PlayerAspects.custom(ratio, label: raw);
    setState(() => _aspect = option);
    final app = context.read<AppState>();
    app.setPlayerCustomAspect(raw);
    app.setPlayerAspect(PlayerAspects.customKey);
    if (_fullscreen) _applyFullscreenOrientation();
  }

  /// 弹窗让用户填画面比例的宽和高（如 21 : 9）
  Future<void> _editCustomAspect() async {
    final config = context.read<AppState>().config;
    final saved = PlayerAspects.parseParts(config.playerCustomAspect);
    final wCtrl =
        TextEditingController(text: _fmtAspectPart(saved?.$1 ?? 16));
    final hCtrl = TextEditingController(text: _fmtAspectPart(saved?.$2 ?? 9));
    String? error;

    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          void submit() {
            final w = double.tryParse(wCtrl.text.trim());
            final h = double.tryParse(hCtrl.text.trim());
            if (w == null || h == null || w <= 0 || h <= 0) {
              setDlg(() => error = '宽和高都要填大于 0 的数字');
              return;
            }
            final r = w / h;
            if (!PlayerAspects.isValidRatio(r)) {
              setDlg(() => error = '比例范围是 1:5 ~ 5:1');
              return;
            }
            // 保留用户填的样子（如 21:9），不化简成 7:3
            Navigator.of(ctx).pop(
              '${_fmtAspectPart(w)}:${_fmtAspectPart(h)}',
            );
          }

          return AlertDialog(
            title: const Text('自定义画面比例'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '填写画面的宽和高，例如 21 : 9。也支持小数，如 2.35 : 1。',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: wCtrl,
                        autofocus: true,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: const InputDecoration(labelText: '宽'),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: Text(':'),
                    ),
                    Expanded(
                      child: TextField(
                        controller: hCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        onSubmitted: (_) => submit(),
                        decoration: const InputDecoration(labelText: '高'),
                      ),
                    ),
                  ],
                ),
                if (error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    error!,
                    style: const TextStyle(
                        fontSize: 12, color: Color(0xFFFF4445)),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: submit,
                child: const Text('应用'),
              ),
            ],
          );
        },
      ),
    );
    wCtrl.dispose();
    hCtrl.dispose();
    if (!mounted || raw == null) return;
    _applyCustomAspect(raw);
  }

  /// 对话框回填用：整数不带小数点，小数最多两位
  String _fmtAspectPart(double v) {
    if ((v - v.roundToDouble()).abs() < 0.001) return v.round().toString();
    return v.toStringAsFixed(2);
  }

  void _selectScale(ScaleOption option) {
    setState(() => _scaleMode = option);
    context.read<AppState>().setPlayerScale(option.key);
  }

  /// 选择播放倍速：立即生效并收起面板。
  ///
  /// 正在长按加速时切换也没关系 —— 直接把加速态清掉，松手时
  /// [_onLongPressEnd] 会回到新选的倍速（而不是写死的 1.0）。
  void _selectSpeed(double speed) {
    setState(() {
      _speed = speed;
      _speedPanelOpen = false;
      _longPressActive = false;
    });
    if (_controller.value.isInitialized) {
      _controller.setPlaybackSpeed(speed);
    }
    // 面板收起后重新开始自动隐藏计时，别让控制层立刻消失
    if (_fullscreen) _scheduleHideControls();
  }

  /// 视频自身的显示比例。
  ///
  /// 优先用播放内核推送的真实尺寸：同一路流里换了分辨率（片头广告 → 正片），
  /// `value.size` 不会更新，只有侧信道知道新的宽高。
  ///
  /// 退而取 `value.size` 而不是 `value.aspectRatio`：后者在尺寸为空时会返回
  /// **1.0**，那会把画面摆进一个正方形里，比横屏拉伸更离谱。尺寸拿不到时退回 16:9。
  double get _naturalAspectRatio {
    final live = _liveSize;
    if (live != null && live.width > 0 && live.height > 0) {
      final ratio = live.width / live.height;
      if (ratio.isFinite && ratio > 0) return ratio;
    }
    final size = _controller.value.size;
    if (size.width > 0 && size.height > 0) {
      final ratio = size.width / size.height;
      if (ratio.isFinite && ratio > 0) return ratio;
    }
    return 16 / 9;
  }

  /// 画面区域实际使用的比例；选「自适应」时等于视频原始比例。
  /// 打开「交换宽高」后取倒数，用于纠正分辨率方向上报反了的源。
  double get _displayAspectRatio {
    final base = _aspect.ratio ?? _naturalAspectRatio;
    final ratio = _flip ? 1 / base : base;
    return (ratio.isFinite && ratio > 0) ? ratio : base;
  }

  void _toggleFlip() {
    setState(() => _flip = !_flip);
    context.read<AppState>().setPlayerFlip(_flip);
    // 宽高对调后横竖关系也可能反过来，全屏时要重新选方向
    if (_fullscreen) _applyFullscreenOrientation();
  }

  /// 画面区域的尺寸（宽度占满传入的可用宽度，高度按需要给）。
  ///
  /// 「适配屏幕 / 原始」要完整显示画面，高度按目标比例折算，超出可用高度时才取满；
  /// 「填充 / 拉伸」要铺满，直接占满可用高度。
  ///
  /// ⚠️ 关键：区域尺寸**不能**总是等于内容的形状。以前这里按比例算框，区域和内容
  /// 天然同形状，于是 contain / cover / fill 摆出来一模一样 —— 看起来就是
  /// 「画面大小（适配屏幕/填充/拉伸）全部失效」。
  Size _stageAreaSize(double boxWidth, double maxHeight) {
    final fit = _scaleMode.fit;
    if (fit == BoxFit.cover || fit == BoxFit.fill) {
      return Size(boxWidth, maxHeight);
    }
    final ratio = _displayAspectRatio;
    var height = ratio > 0 ? boxWidth / ratio : maxHeight;
    if (!height.isFinite || height <= 0 || height > maxHeight) height = maxHeight;
    return Size(boxWidth, height);
  }

  // --------------------------------------------------------------------------
  // 界面
  // --------------------------------------------------------------------------

  /// 系统返回键：全屏时先退出全屏，再按一次才退出播放页。
  ///
  /// 用 `PopScope` 而不是已废弃的 `WillPopScope`。
  /// `canPop` 是在 build 时求值的 —— 第一次返回把 `_fullscreen` 置 false 并触发重建，
  /// `canPop` 随之变成 true，第二次返回才真正 pop。
  /// ⚠️ 拦截分支里**不要**自己调 `Navigator.pop()`，否则会和系统正在进行的
  /// pop 流程打架（重复出栈 / 直接把播放页也弹掉）。
  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    // 大屏分栏（判断条件与 `_buildPortraitBody` 内一致）：右栏头部已经有大号片名，
    // 标题栏再重复一遍没意义，改成显示当前视频源，方便知道自己是在哪条线路上看片。
    final wideSplit = !_fullscreen &&
        !_inPip &&
        screen.width >= _splitWideThreshold &&
        screen.width > screen.height;
    final siteName = wideSplit
        ? (context.read<AppState>().siteOf(widget.siteKey)?.name ?? '播放')
        : (_title.isEmpty ? '播放' : _title);
    return PopScope(
      // PiP 模式下不响应系统返回：避免退出 PiP 时直接把播放页（乃至 App）pop 掉；
      // 退 PiP 由用户点小窗展开 / 上滑关闭，原生侧会回传 onPipModeChanged(false)。
      canPop: !_fullscreen && !_inPip,
      onPopInvokedWithResult: (didPop, result) {
        // didPop == true：系统已放行，无需接管
        if (didPop) return;
        if (_fullscreen) {
          _toggleFullscreen();
        }
        // _inPip 时什么都不做：交还给系统处理 PiP 窗口
      },
      child: Scaffold(
        backgroundColor: (_fullscreen || _inPip) ? Colors.black : null,
        appBar: (_fullscreen || _inPip)
            ? null
            : AppBar(title: Text(siteName)),
        body: _inPip
            ? _buildPipBody()
            : (_fullscreen ? _buildFullscreenBody() : _buildPortraitBody()),
      ),
    );
  }

  /// 底部系统手势条（平板/全面屏底部那条「小白条」）占的高度。
  ///
  /// Android 15 起（targetSdk 35）窗口被强制画到手势条下面，`Scaffold` 的 body
  /// 不会自动避让，贴底的按钮文字就被那条白杠压住。这里用 `viewPadding` 而非
  /// `padding`：它不会被上层 `SafeArea` / `removePadding` 消耗掉，拿到的始终是
  /// 系统原始内边距；本来就不含手势条的机型（非 edge-to-edge）这里返回 0，
  /// 不会多留白。
  double get _bottomInset => MediaQuery.viewPaddingOf(context).bottom;

  Widget _buildPortraitBody() {
    return LayoutBuilder(
      builder: (context, constraints) {
        // 大屏（平板横屏 / 桌面窗口）走左右分栏，手机与竖屏平板保持原来的上下布局
        if (constraints.maxWidth >= _splitWideThreshold &&
            constraints.maxWidth > constraints.maxHeight) {
          return _buildWideBody(constraints);
        }
        final frame = _stageAreaSize(
          constraints.maxWidth,
          constraints.maxHeight * _portraitMaxHeightRatio,
        );
        return Column(
          children: [
            _buildVideoArea(frame),
            _buildControlPanel(),
            Expanded(child: _buildInfo()),
          ],
        );
      },
    );
  }

  /// 宽屏分栏：左栏「画面 + 控制面板」，右栏「影片详情 + 选集 + 播放信息」。
  ///
  /// 两栏各自撑满可用高度：左栏的画面在剩余空间里居中（16:9 片源在宽屏上通常
  /// 先受高度约束，上下留黑边属正常），控制面板贴在画面下方；右栏头部固定
  /// （封面 + 片名 + 元信息），下方内容独立滚动，翻简介不会把标题带走。
  Widget _buildWideBody(BoxConstraints constraints) {
    // 右栏宽度随屏宽增长，但夹在 300~420：太窄塞不下选集网格，太宽会把画面挤小。
    final sideWidth =
        (constraints.maxWidth * 0.30).clamp(300.0, 420.0).toDouble();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Column(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, inner) {
                    final frame =
                        _stageAreaSize(inner.maxWidth, inner.maxHeight);
                    return ColoredBox(
                      color: Colors.black,
                      child: Center(child: _buildVideoArea(frame)),
                    );
                  },
                ),
              ),
              // 底部留出系统手势条的高度：否则「暂停/倍速/全屏」这排按钮的文字
              // 会被小白条压住（横屏平板尤其明显）。
              Padding(
                padding: EdgeInsets.only(bottom: _bottomInset),
                child: _buildControlPanel(),
              ),
            ],
          ),
        ),
        VerticalDivider(width: 1, thickness: 1, color: _borderColor),
        SizedBox(width: sideWidth, child: _buildWideSidePanel()),
      ],
    );
  }

  /// 宽屏右栏：头部（封面 / 片名 / 元信息）固定，其余内容滚动。
  Widget _buildWideSidePanel() {
    final detail = _detail;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
          child: _buildSideHeader(),
        ),
        const Divider(height: 1),
        Expanded(
          child: detail == null
              ? Center(
                  child: _detailLoading
                      ? const CircularProgressIndicator()
                      : Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            '没有拿到影片详情\n可继续播放，或换个视频源试试',
                            textAlign: TextAlign.center,
                            style:
                                TextStyle(fontSize: 12.5, color: _fgDim),
                          ),
                        ),
                )
              : SingleChildScrollView(
                  // 底部同样避开手势条：最后那行「播放信息」原本会被小白条盖掉
                  padding: EdgeInsets.fromLTRB(16, 14, 16, 24 + _bottomInset),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (detail.director.isNotEmpty)
                        _buildSideLine('导演', detail.director),
                      if (detail.actor.isNotEmpty)
                        _buildSideLine('演员', detail.actor),
                      if (detail.des.isNotEmpty) ...[
                        if (detail.director.isNotEmpty ||
                            detail.actor.isNotEmpty)
                          const SizedBox(height: 6),
                        _buildSideSectionTitle('简介'),
                        const SizedBox(height: 6),
                        Text(
                          detail.des,
                          style: TextStyle(
                            fontSize: 12.5,
                            height: 1.65,
                            color: _fgDim,
                          ),
                        ),
                      ],
                      if (_lines.length > 1) ...[
                        const SizedBox(height: 18),
                        _buildSideSectionTitle(
                            '线路 · ${_lines[_lineIndex].name}'),
                        const SizedBox(height: 10),
                        _buildLineWrap(
                          current: _lineIndex,
                          onTap: _switchLine,
                        ),
                      ],
                      if (_playList.length > 1) ...[
                        const SizedBox(height: 18),
                        _buildSideSectionTitle(
                            '选集 · 共 ${_playList.length} 集'),
                        const SizedBox(height: 10),
                        _buildEpisodeWrap(),
                      ],
                      const SizedBox(height: 18),
                      _buildPlaybackInfo(),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  /// 宽屏右栏头部：封面 + 片名 + 「正在播放第 N 集」+ 年份/地区/类型等。
  Widget _buildSideHeader() {
    final detail = _detail;
    final name = (detail != null && detail.name.isNotEmpty)
        ? detail.name
        : (_title.isEmpty ? '播放' : _title);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final metas = <String>[
      if (detail != null) ...[
        detail.year,
        detail.area,
        detail.type,
        detail.lang,
        detail.note,
      ],
    ].where((e) => e.isNotEmpty).toList();
    // 多集影片把「正在播放哪一集」单独标一行
    final episode = (_playList.length > 1 && _title.isNotEmpty) ? _title : '';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 86,
            height: 122,
            child: PosterCover(
              pic: detail?.pic ?? '',
              isDark: isDark,
              memCacheWidth: 300,
            ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  height: 1.3,
                ),
              ),
              if (episode.isNotEmpty) ...[
                const SizedBox(height: 5),
                Text(
                  '正在播放 · $episode',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: _accent,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
              if (metas.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final text in metas)
                      Text(
                        text,
                        style: TextStyle(fontSize: 12, color: _fgDim),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 右栏「导演 / 演员」这类「标签 + 内容」的一行。
  Widget _buildSideLine(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: RichText(
        text: TextSpan(
          style: TextStyle(fontSize: 12.5, height: 1.6, color: _fg),
          children: [
            TextSpan(text: '$label  ', style: TextStyle(color: _fgDim)),
            TextSpan(text: value),
          ],
        ),
      ),
    );
  }

  Widget _buildSideSectionTitle(String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: _fgDim,
      ),
    );
  }

  /// 右栏选集：序号型标签（「第01集」）显示数字，一行能多放几集；
  /// 综艺那种「第1期上」「261021偏爱日记」显示原名，否则几十集全是数字，
  /// 根本分不清哪期是哪天播的。
  Widget _buildEpisodeWrap() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < _playList.length; i++)
          _buildEpisodeChip(index: i, item: _playList[i]),
      ],
    );
  }

  Widget _buildEpisodeChip({required int index, required PlayItem item}) {
    final selected = item.value == _currentUrl;
    // 纯序号标签压缩成数字；其余（日期、上下期、加更…）原样显示
    final compact = item.isPlainIndex;
    return InkWell(
      // 当前集不用再点（点了也是重开同一个地址，还会打断播放）
      onTap: selected ? null : () => _switchEpisode(item),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        // 数字方块定宽 44 保持整齐；文字标签按内容撑开，过长的省略
        constraints: const BoxConstraints(minWidth: 44, maxWidth: 140),
        height: 34,
        padding: compact ? null : const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? _accent : Colors.transparent,
          border: Border.all(color: selected ? _accent : _borderColor),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          compact ? '${index + 1}' : item.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? Colors.white : _fg,
          ),
        ),
      ),
    );
  }

  /// 画中画（PiP）模式下的画面：整屏纯黑底 + 居中视频 + 字幕，**不含任何控件**
  /// （无标题栏、无进度条、无控制按钮、无详情）。这样 PiP 窗口里就是「全屏视频」，
  /// 而不是把整页（含控件）缩小塞进角落。字幕属于画面内容，所以照常显示。
  Widget _buildPipBody() {
    // 仅桌面端（Windows/macOS/Linux）需要手动退出浮窗：系统无原生 PiP 关闭键。
    final isDesktop = Theme.of(context).platform == TargetPlatform.windows ||
        Theme.of(context).platform == TargetPlatform.macOS ||
        Theme.of(context).platform == TargetPlatform.linux;
    return LayoutBuilder(
      builder: (context, constraints) {
        final frame = _stageAreaSize(constraints.maxWidth, constraints.maxHeight);
        return Stack(
          children: [
            Positioned.fill(
              child: isDesktop
                  // 悬停时显示「移动」光标，提示这个无边框小窗可以直接拖。
                  ? MouseRegion(
                      cursor: SystemMouseCursors.move,
                      child: GestureDetector(
                        // 小窗无边框，拖动只能交给系统移动循环（原生 startDrag）；
                        // 双击画面还原窗口。
                        onPanStart: (_) => _startPipDrag(),
                        onDoubleTap: _exitPip,
                        child: Container(
                          color: Colors.black,
                          child: Center(child: _buildStage(frame)),
                        ),
                      ),
                    )
                  : Container(
                      color: Colors.black,
                      child: Center(child: _buildStage(frame)),
                    ),
            ),
            // 小窗里也要字幕：同样按 frame 尺寸居中一份。字幕层自己是
            // IgnorePointer，不会抢走小窗的拖动 / 双击还原。
            Positioned.fill(
              child: Center(
                child: SizedBox(
                  width: frame.width,
                  height: frame.height,
                  child: _buildSubtitleLayer(frame),
                ),
              ),
            ),
            // 缩放热区：无边框小窗没有系统可命中的边框（鼠标消息又都发给 Flutter
            // 子视图），所以在 Flutter 侧沿四边/四角铺一圈透明热区，拖到就让原生
            // 进入系统的缩放循环。压在视频之上、退出按钮之下。
            if (isDesktop) ...[
              _pipResizeHandle(
                ht: _kHtLeft,
                cursor: SystemMouseCursors.resizeLeftRight,
                left: 0,
                top: _kPipCorner,
                bottom: _kPipCorner,
                width: _kPipEdge,
              ),
              _pipResizeHandle(
                ht: _kHtRight,
                cursor: SystemMouseCursors.resizeLeftRight,
                right: 0,
                top: _kPipCorner,
                bottom: _kPipCorner,
                width: _kPipEdge,
              ),
              _pipResizeHandle(
                ht: _kHtTop,
                cursor: SystemMouseCursors.resizeUpDown,
                top: 0,
                left: _kPipCorner,
                right: _kPipCorner,
                height: _kPipEdge,
              ),
              _pipResizeHandle(
                ht: _kHtBottom,
                cursor: SystemMouseCursors.resizeUpDown,
                bottom: 0,
                left: _kPipCorner,
                right: _kPipCorner,
                height: _kPipEdge,
              ),
              _pipResizeHandle(
                ht: _kHtTopLeft,
                cursor: SystemMouseCursors.resizeUpLeftDownRight,
                left: 0,
                top: 0,
                width: _kPipCorner,
                height: _kPipCorner,
              ),
              _pipResizeHandle(
                ht: _kHtTopRight,
                cursor: SystemMouseCursors.resizeUpRightDownLeft,
                right: 0,
                top: 0,
                width: _kPipCorner,
                height: _kPipCorner,
              ),
              _pipResizeHandle(
                ht: _kHtBottomLeft,
                cursor: SystemMouseCursors.resizeUpRightDownLeft,
                left: 0,
                bottom: 0,
                width: _kPipCorner,
                height: _kPipCorner,
              ),
              _pipResizeHandle(
                ht: _kHtBottomRight,
                cursor: SystemMouseCursors.resizeUpLeftDownRight,
                right: 0,
                bottom: 0,
                width: _kPipCorner,
                height: _kPipCorner,
              ),
            ],
            // 右上角退出按钮：**只在桌面端显示**。
            //
            // 桌面端的无边框小窗没有任何系统装饰，只能靠这个按钮 / 双击画面 /
            // Alt+F4 退出，所以必须给一个可见入口。
            // Android / iOS 的系统 PiP 窗口**自带关闭按钮**（右上角 ×），再叠一个
            // Flutter 按钮既多余、在 PiP 里又点不动（用户 2026-10-16 反馈），故隐藏。
            //
            // 位置往内收（right 让开右上角的缩放热区、top 让开上边缘热区），
            // 否则按钮会盖住右上角的缩放把手。
            if (isDesktop)
              Positioned(
                top: _kPipCorner + 4,
                right: _kPipCorner - 6,
                child: Material(
                  color: Colors.black54,
                  shape: const CircleBorder(),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: _exitPip,
                    child: const Padding(
                      padding: EdgeInsets.all(6),
                      child: Icon(Icons.close, size: 18, color: Colors.white),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 小窗（模拟画中画）的一个缩放把手。[ht] 是 Win32 的边框命中码
  /// （HTLEFT=10 / HTRIGHT=11 / HTTOP=12 / HTTOPLEFT=13 / HTTOPRIGHT=14 /
  /// HTBOTTOM=15 / HTBOTTOMLEFT=16 / HTBOTTOMRIGHT=17），原生据此让系统进入
  /// 对应方向的缩放循环（StartPipResize）。
  Widget _pipResizeHandle({
    required int ht,
    required MouseCursor cursor,
    double? left,
    double? top,
    double? right,
    double? bottom,
    double? width,
    double? height,
  }) {
    return Positioned(
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      width: width,
      height: height,
      child: MouseRegion(
        cursor: cursor,
        child: GestureDetector(
          // opaque：热区必须吃掉指针，否则下面的「拖动窗口」手势会和缩放抢同一个
          // 指针（两者都会进手势竞技场，谁赢不确定）。
          behavior: HitTestBehavior.opaque,
          onPanStart: (_) => _startPipResize(ht),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  /// 桌面端小窗缩放：**先摘掉视频纹理**再让原生进入系统缩放循环。
  /// 改窗口「尺寸」才是之前让整个程序卡死的那条路径（fvp 的 D3D11 共享纹理
  /// 出帧与引擎重建渲染表面互等），所以整个拖拽期间都不挂纹理（画面黑一会儿，
  /// 音频继续）；松开鼠标后循环返回，再挂回纹理。
  Future<void> _startPipResize(int ht) async {
    if (_windowChangeBusy) return;
    _windowChangeBusy = true;
    try {
      await _withVideoDetached(() async {
        try {
          await _pipChannel.invokeMethod('resizeStart', {'edge': ht});
        } catch (_) {}
      });
    } finally {
      _windowChangeBusy = false;
    }
  }

  /// 全屏标题栏：最左边是返回按钮（退出全屏，回到竖屏播放页），右边片名 / 集数。
  ///
  /// 只在全屏出现；竖屏播放页本身有 AppBar，不重复。
  Widget _buildFullscreenTitleBar() {
    final name = _detail?.name.isNotEmpty == true ? _detail!.name : _title;
    // 多集影片把「当前集」放在副标题；片名本身就是集名时不再重复一遍
    final episode =
        (_playList.length > 1 && _title.isNotEmpty && _title != name)
            ? _title
            : '';
    // 右上角实时网速徽标压在这一行的右端，给它留出空位，免得盖住标题文字
    final reserveRight = (_showSpeed && _netStats != null) ? 92.0 : 12.0;
    return DecoratedBox(
      decoration: const BoxDecoration(
        // 自上而下的黑色渐变：保证白字压在亮画面上也看得清
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xB3000000), Color(0x00000000)],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(4, 2, reserveRight, 6),
          child: Row(
            children: [
              IconButton(
                onPressed: _toggleFullscreen,
                icon: const Icon(Icons.arrow_back_rounded),
                color: Colors.white,
                tooltip: '退出全屏',
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      name.isEmpty ? '播放' : name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (episode.isNotEmpty)
                      Text(
                        episode,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                        ),
                      ),
                  ],
                ),
              ),
              // 非原速时常驻一个倍速标记：全屏看片容易忘了自己开过倍速
              if (_speed != 1.0)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0x33FFFFFF),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${_fmtSpeed(_speed)}×',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFullscreenBody() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final frame = _stageAreaSize(constraints.maxWidth, constraints.maxHeight);
        return Stack(
          children: [
            Positioned.fill(
              child: Center(child: _buildStage(frame)),
            ),
            // 字幕必须单独铺一层：全屏走的是 _buildStage（不含字幕），直接换成
            // _buildVideoArea 会多带一个点击目标是「切全屏」的手势层，和下面这层
            // 抢事件。所以按 frame 尺寸自己居中一份，位置和竖屏一致。
            Positioned.fill(
              child: Center(
                child: SizedBox(
                  width: frame.width,
                  height: frame.height,
                  child: _buildSubtitleLayer(frame),
                ),
              ),
            ),
            // 跳转中同样要在全屏中央转圈：全屏走的是 _buildStage，共用这层
            // 起播/失败时 _buildStageContent 自己已经有提示，别叠两个圈
            if (_initialized && !_hasError && _busyIndicator)
              Positioned.fill(child: IgnorePointer(child: _buildSeekBusy())),
            // 手势层铺满整屏（两侧留黑也能滑），但压在控制层之下。
            // 全屏时单击开关控制层，所以这里要多接管 onTap。
            _buildGestureLayer(onTap: _toggleControls),
            // 顶部标题栏：返回按钮 + 片名 / 集数。与底部控制层同步淡入淡出，
            // 收起时不拦截指针，点击能穿透到手势层。
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: Listener(
                    // 碰到标题栏也算「有操作」，重新计时自动隐藏
                    onPointerDown: (_) => _scheduleHideControls(),
                    child: _buildFullscreenTitleBar(),
                  ),
                ),
              ),
            ),
            // 控制层：淡入淡出；收起时用 IgnorePointer 让点击穿透到手势层
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: Listener(
                    // 摸到控制层就把自动隐藏重新计时（拖动进度条时不会中途消失）
                    onPointerDown: (_) => _scheduleHideControls(),
                    child: _buildOverlayControls(),
                  ),
                ),
              ),
            ),
            // 右上角实时网速 / 码率：与控制层无关，一直显示。
            // 套 IgnorePointer —— 否则这块区域会吃掉点击，右上角变成「点了没反应」的死区。
            if (_showSpeed && _netStats != null)
              Positioned(
                top: 10,
                right: 12,
                child: IgnorePointer(child: _buildNetStatsBadge(_netStats!)),
              ),
            if (_gestureActive)
              Positioned.fill(
                child: IgnorePointer(child: _buildGestureHud()),
              ),
            // 双指上下滑调倍速的居中提示，松手即消失，不跟控制层联动
            if (_speedGestureActive)
              Positioned.fill(
                child: IgnorePointer(child: _buildSpeedGestureHud()),
              ),
            // 左右滑动快进 / 快退的居中提示
            if (_seekActive)
              Positioned.fill(
                child: IgnorePointer(child: _buildSeekHud()),
              ),
            // 长按加速提示（左上），与控制层无关，套 IgnorePointer 避免吃掉点击。
            // 控制层可见时往下让开标题栏的返回按钮。
            if (_longPressActive)
              Positioned(
                top: _controlsVisible ? 64 : 10,
                left: 12,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xB3000000),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      child: Text(
                        '长按加速 ${_longPressRate.toStringAsFixed(1)}×',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 右上角的实时网速浮层。
  ///
  /// 缓冲已满时播放器不再下载，插件给的速度是「上一次采样」的值，
  /// 这时把速度调暗、并标一个「·」，避免被当成当前网速。
  Widget _buildNetStatsBadge(PlayerNetworkStats stats) {
    final stale = !stats.fresh;
    final speedColor = stale ? Colors.white54 : const Color(0xFF6DD143);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xB3000000),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.arrow_downward_rounded, size: 13, color: speedColor),
            const SizedBox(width: 3),
            Text(
              VideoNetworkStats.formatSpeed(stats.speedBps),
              style: TextStyle(
                fontSize: 12,
                height: 1.2,
                fontWeight: FontWeight.w600,
                color: speedColor,
              ),
            ),
            if (stale)
              const Text(
                ' ·',
                style: TextStyle(fontSize: 12, color: Colors.white54),
              ),
          ],
        ),
      ),
    );
  }

  // --------------------------------------------------------------------------
  // 全屏手势：左右滑动快进快退 + 长按加速
  // --------------------------------------------------------------------------

  /// 当前播放进度的归一化比例（0~1）
  double get _positionFraction {
    final total = _controller.value.duration.inMilliseconds;
    if (total <= 0) return 0;
    return (_controller.value.position.inMilliseconds / total).clamp(0.0, 1.0);
  }

  /// 横向滑动起点：记下当前进度与手指横坐标，整屏宽度对应 [_seekSpanSeconds] 秒。
  void _onSeekStart(DragStartDetails details, double width) {
    if (!_fullscreen) return;
    if (!_controller.value.isInitialized) return;
    setState(() {
      _seekActive = true;
      _seekBaseFraction = _positionFraction;
      _seekStartDx = details.localPosition.dx;
      _seekTrackWidth = width;
      _seekDeltaSeconds = 0;
      _seekPreviewFraction = _seekBaseFraction;
    });
  }

  void _onSeekUpdate(DragUpdateDetails details) {
    if (!_seekActive) return;
    final total = _controller.value.duration.inMilliseconds.toDouble();
    if (total <= 0 || _seekTrackWidth <= 0) return;
    final deltaFraction = ((details.localPosition.dx - _seekStartDx) /
            _seekTrackWidth) *
        (_seekSpanSeconds * 1000 / total);
    final fraction = (_seekBaseFraction + deltaFraction).clamp(0.0, 1.0);
    setState(() {
      _seekPreviewFraction = fraction;
      _seekDeltaSeconds = (fraction - _seekBaseFraction) * total / 1000;
    });
    _controller.seekTo(Duration(milliseconds: (fraction * total).round()));
  }

  void _onSeekEnd() {
    if (!_seekActive) return;
    final total = _controller.value.duration.inMilliseconds;
    // 抬手目标要在清空预览值之前算出来
    final target = total > 0
        ? Duration(milliseconds: (total * _seekPreviewFraction).round())
        : Duration.zero;
    setState(() {
      _seekActive = false;
      _seekPreviewFraction = 0;
      _seekDeltaSeconds = 0;
    });
    if (total > 0) _beginSeekBusy(target);
  }

  /// 跳转开始：延迟 180ms 显形（跳得近时根本不闪），画面真的恢复后收起，
  /// 最长挂 8 秒兜底（跳片尾 / seek 失败时不能一直转下去）。
  void _beginSeekBusy(Duration target) {
    _seekTargetMs = target.inMilliseconds;
    _seekPoll?.cancel();
    _seekShowTimer?.cancel();
    _seekShowTimer = Timer(const Duration(milliseconds: 180), () {
      // `_seekPoll` 已被收尾清空 = seek 已经完成，不必再闪一下
      if (!mounted || _seekPoll == null) return;
      setState(() => _seekBusy = true);
    });
    var ticks = 0;
    var lastPos = -1;
    _seekPoll = Timer.periodic(const Duration(milliseconds: 120), (timer) {
      ticks++;
      final value = _controller.value;
      if (!value.isInitialized) {
        timer.cancel();
        _endSeekBusy();
        return;
      }
      final pos = value.position.inMilliseconds;
      final arrived = (pos - _seekTargetMs).abs() <= 1200;
      // position 会被乐观地设成目标值，光看「到达」会在还黑着的时候就收起；
      // 播放中必须看到它真的往前走了（第二个 tick 起才算）再收。
      final advancing = lastPos >= 0 && pos > lastPos;
      if (lastPos < 0) lastPos = pos;
      final settled = arrived &&
          !value.isBuffering &&
          (!value.isPlaying || (advancing && ticks > 1));
      if (settled || ticks >= 66) {
        timer.cancel();
        _endSeekBusy();
      }
    });
  }

  void _endSeekBusy() {
    _seekPoll?.cancel();
    _seekPoll = null;
    _seekShowTimer?.cancel();
    _seekShowTimer = null;
    if (_seekBusy && mounted) setState(() => _seekBusy = false);
  }

  /// 长按开始：把播放速度提到设定的倍率。
  /// video_player 底层走 ExoPlayer 的 PlaybackParameters，支持任意正数倍率，
  /// 大于 2.0 时会用跳帧方式实现，2 / 4 / 8 都没问题。
  void _onLongPressStart() {
    if (!_fullscreen) return;
    if (!_controller.value.isInitialized) return;
    // 当前倍速已经不低于长按倍率时，「加速」没有意义（甚至是降速），直接忽略
    if (_speed >= _longPressRate) return;
    _controller.setPlaybackSpeed(_longPressRate);
    setState(() => _longPressActive = true);
  }

  /// 长按结束：回到用户选定的倍速（默认 1.0 原速）。
  void _onLongPressEnd() {
    _controller.setPlaybackSpeed(_speed);
    setState(() => _longPressActive = false);
  }

  // --------------------------------------------------------------------------
  // 全屏双指上下滑调倍速
  // --------------------------------------------------------------------------

  /// 双指平均纵向位置；没有手指时返回 0（调用前都会先确认非空）。
  double get _pointersAvgY {
    if (_pointers.isEmpty) return 0;
    var sum = 0.0;
    for (final p in _pointers.values) {
      sum += p.dy;
    }
    return sum / _pointers.length;
  }

  /// 找 [speed] 落在 [_kSpeedOptions] 的哪一档；不是档位值就取最接近的。
  ///
  /// 正常路径下 _speed 只会是档位值，但兜一下比 indexOf 返回 -1 安全。
  int _speedIndexOf(double speed) {
    final exact = _kSpeedOptions.indexOf(speed);
    if (exact >= 0) return exact;
    var best = 0;
    var bestDiff = double.infinity;
    for (var i = 0; i < _kSpeedOptions.length; i++) {
      final diff = (_kSpeedOptions[i] - speed).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        best = i;
      }
    }
    return best;
  }

  // 只搬运 id 和坐标，不接事件对象类型：Listener 的回调签名会把类型推断好，
  // 本文件就不必额外 import gestures。

  void _handlePointerDown(int pointer, Offset position) {
    _pointers[pointer] = position;
    if (_pointers.length == 2) _beginSpeedGesture();
  }

  void _handlePointerMove(int pointer, Offset position) {
    if (!_pointers.containsKey(pointer)) return;
    _pointers[pointer] = position;
    if (_speedGestureActive) _updateSpeedGesture();
  }

  void _handlePointerUp(int pointer) {
    _pointers.remove(pointer);
    if (_speedGestureActive && _pointers.length < 2) _endSpeedGesture();
  }

  /// 第二根手指落下：转入倍速手势。
  ///
  /// 同时把单指那套手势全部作废 —— 亮度/音量停在当前值不回滚（回滚会变成
  /// 「滑到一半自己弹回去」），长按加速直接收回，否则两个速度会互相覆盖。
  void _beginSpeedGesture() {
    if (!_fullscreen) return;
    if (!_controller.value.isInitialized) return;
    if (_gestureActive) setState(() => _gestureActive = false);
    if (_seekActive) _onSeekEnd();
    if (_longPressActive) _onLongPressEnd();
    final index = _speedIndexOf(_speed);
    setState(() {
      _speedGestureActive = true;
      _speedGestureStartY = _pointersAvgY;
      _speedGestureStartIndex = index;
      _speedGestureIndex = index;
    });
  }

  /// 双指上下滑：实时换算档位，上滑加速、下滑减速。
  ///
  /// 用「相对起点」而不是「每次增量累加」：滑过头能往回滑修正，
  /// 也不会因为手指抖动一路漂到底。
  void _updateSpeedGesture() {
    final startY = _speedGestureStartY;
    if (startY == null) return;
    // 上滑时平均 Y 变小 → 差值为正 → 档位递增
    final steps = ((startY - _pointersAvgY) / _kSpeedGestureStep).round();
    // num.clamp 返回 num，直接拿去索引会编译不过，得显式转 int
    final next = (_speedGestureStartIndex + steps)
        .clamp(0, _kSpeedOptions.length - 1)
        .toInt();
    if (next == _speedGestureIndex) return;
    _speedGestureIndex = next;
    _selectSpeed(_kSpeedOptions[next]);
  }

  void _endSpeedGesture() {
    if (!_speedGestureActive) return;
    setState(() {
      _speedGestureActive = false;
      _speedGestureStartY = null;
    });
  }

  /// 双指调倍速时的居中提示：当前倍速 + 操作方向，到顶/到底给个明确反馈。
  Widget _buildSpeedGestureHud() {
    final atMax = _speed >= _kSpeedOptions.last;
    final atMin = _speed <= _kSpeedOptions.first;
    final hint = atMax
        ? '已是最快'
        : atMin
            ? '已是最慢'
            : '双指上滑加速 · 下滑减速';
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        decoration: BoxDecoration(
          color: const Color(0xD9000000),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  atMax
                      ? Icons.keyboard_double_arrow_up_rounded
                      : Icons.speed_rounded,
                  color: Colors.white,
                  size: 24,
                ),
                const SizedBox(width: 10),
                Text(
                  '${_fmtSpeed(_speed)}×',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              hint,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  /// 左右滑动 seek 时的居中提示：目标时间 + 快进 / 快退秒数。
  Widget _buildSeekHud() {
    final duration = _controller.value.duration;
    final target = Duration(
      milliseconds: (_seekPreviewFraction * duration.inMilliseconds).round(),
    );
    final delta = _seekDeltaSeconds;
    final sign = delta >= 0 ? '+' : '−';
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        decoration: BoxDecoration(
          color: const Color(0xD9000000),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${_fmt(target)} / ${_fmt(duration)}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '$sign ${delta.abs().toStringAsFixed(0)} 秒',
              style: TextStyle(
                color: delta >= 0 ? const Color(0xFF6DD143) : Colors.white,
                fontSize: 13,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 画面手势层（竖屏画面区域 / 全屏共用）。
  ///
  /// 左半屏上下滑动调亮度、右半屏调音量，向上滑为增大；双击暂停 / 继续。
  /// 必须是 `HitTestBehavior.opaque`：竖屏时它盖在 `_buildStage` 之上，
  /// 命中即止，所以下层的点击收不到 —— 双击也得在本层处理。
  ///
  /// [onTap] 是单击回调，两处传的不一样：
  /// - 全屏传 `_toggleControls`：单击画面显示 / 收起进度条与按钮行；
  /// - 竖屏播放页传 `_toggleFullscreen`：单击画面直接进全屏。
  /// 不传则本层不接管单击（例如加载中 / 失败时压根不挂这一层）。
  ///
  /// ⚠️ 本层同时挂了 `onDoubleTap`，两者在手势竞技场里会竞争：单击必须等
  /// 双击判定超时（约 300ms）才触发，所以「点一下进全屏」会有约 0.3 秒延迟。
  /// 想做到即点即全屏，只能去掉竖屏的双击暂停。
  Widget _buildGestureLayer({VoidCallback? onTap}) {
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final halfWidth = constraints.maxWidth / 2;
          final width = constraints.maxWidth;
          final span =
              constraints.maxHeight * 0.7 > 0 ? constraints.maxHeight * 0.7 : 400.0;
          final gesture = GestureDetector(
            behavior: HitTestBehavior.opaque,
            // 单击：全屏是「显示 / 收起控制层」，竖屏是「进全屏」
            onTap: onTap,
            // 双击暂停 / 继续，与竖屏一致
            onDoubleTap: _togglePlay,
            // 左半屏上下滑调亮度、右半屏调音量，向上滑为增大
            onVerticalDragStart: (details) {
              // 双指已在屏幕上时这一层让给倍速手势，别顺手把亮度/音量改了
              if (_pointers.length >= 2) return;
              final isBrightness = details.localPosition.dx < halfWidth;
              setState(() {
                _gestureActive = true;
                _gestureIsBrightness = isBrightness;
                _gestureValue = isBrightness ? _brightness : _volume;
                _gestureSpan = span;
              });
            },
            onVerticalDragUpdate: (details) {
              if (_pointers.length >= 2) return;
              if (!_gestureActive) return;
              // dy 为负（向上滑）时增大
              final next =
                  (_gestureValue - details.delta.dy / _gestureSpan).clamp(0.0, 1.0).toDouble();
              setState(() => _gestureValue = next);
              if (_gestureIsBrightness) {
                _brightness = next;
                SystemControl.setBrightness(next);
              } else {
                _volume = next;
                SystemControl.setVolume(next);
              }
            },
            onVerticalDragEnd: (_) => setState(() => _gestureActive = false),
            onVerticalDragCancel: () => setState(() => _gestureActive = false),
            // 全屏左右滑动快进 / 快退（横竖手势由 Flutter 竞技场自动按主方向分流，
            // 不需要手动判断）。只在全屏启用，竖屏无此手势。
            onHorizontalDragStart: _fullscreen
                ? (d) {
                    if (_pointers.length >= 2) return;
                    _onSeekStart(d, width);
                  }
                : null,
            onHorizontalDragUpdate: _fullscreen
                ? (d) {
                    if (_pointers.length >= 2) return;
                    _onSeekUpdate(d);
                  }
                : null,
            onHorizontalDragEnd: _fullscreen ? (_) => _onSeekEnd() : null,
            onHorizontalDragCancel: _fullscreen ? () => _onSeekEnd() : null,
            // 全屏长按加速：按下提到倍率速度，松手恢复 1.0
            onLongPressStart: _fullscreen ? (_) => _onLongPressStart() : null,
            onLongPressEnd: _fullscreen ? (_) => _onLongPressEnd() : null,
          );
          // 双指手势只能靠原始指针事件去数：GestureDetector 的 scale 与
          // vertical / horizontal drag 在同一层互斥（scale 是它们的超集），
          // 挂上去会直接断言失败。所以用 Listener 在旁边旁听 —— 它不参与
          // 手势竞技场，单指那套识别器一点不受影响，只是多拿到一份指针流水。
          // 竖屏不挂（双指调倍速只做全屏）。
          if (!_fullscreen) return gesture;
          return Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _handlePointerDown(e.pointer, e.localPosition),
            onPointerMove: (e) => _handlePointerMove(e.pointer, e.localPosition),
            onPointerUp: (e) => _handlePointerUp(e.pointer),
            onPointerCancel: (e) => _handlePointerUp(e.pointer),
            child: gesture,
          );
        },
      ),
    );
  }

  /// 滑动过程中居中的提示：图标 + 「亮度/音量 xx%」+ 进度条
  Widget _buildGestureHud() {
    final isBrightness = _gestureIsBrightness;
    final value = _gestureValue.clamp(0.0, 1.0).toDouble();
    final IconData icon;
    if (isBrightness) {
      icon = Icons.brightness_medium_rounded;
    } else if (value <= 0) {
      icon = Icons.volume_off_rounded;
    } else if (value < 0.5) {
      icon = Icons.volume_down_rounded;
    } else {
      icon = Icons.volume_up_rounded;
    }
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        decoration: BoxDecoration(
          color: const Color(0xD9000000),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: Colors.white, size: 24),
                const SizedBox(width: 10),
                Text(
                  '${isBrightness ? '亮度' : '音量'} ${(value * 100).round()}%',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              width: 160,
              height: 5,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(3),
              ),
              child: FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: value,
                child: const ColoredBox(
                  color: Colors.white,
                  child: SizedBox(height: 5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 跳转中的中央转圈：半透明圆底 + 细白环，跟播放器惯用的 buffer 提示一致。
  /// 自己不吃指针（外面对它包了 `IgnorePointer`），跳转期间点击仍能落到手势层。
  Widget _buildSeekBusy() {
    return Center(
      child: Container(
        width: 54,
        height: 54,
        decoration: const BoxDecoration(
          color: Color(0x8A000000),
          shape: BoxShape.circle,
        ),
        child: const Padding(
          padding: EdgeInsets.all(15),
          child: CircularProgressIndicator(
            strokeWidth: 2.4,
            color: Colors.white,
          ),
        ),
      ),
    );
  }

  /// 竖屏：黑底容器的高度就是画面区域的高度，区域形状见 `_stageAreaSize`。
  ///
  /// 画面之上再叠一层手势层（与全屏同一套实现）：左半屏上下滑调亮度、
  /// 右半屏调音量、双击暂停，**单击画面进全屏**。只在视频就绪后挂上，
  /// 加载中 / 失败时不拦点击（失败界面上还有「用外部播放器打开」按钮要点）。
  Widget _buildVideoArea(Size area) {
    final interactive = _initialized && !_hasError;
    return ColoredBox(
      color: Colors.black,
      child: SizedBox(
        width: area.width,
        height: area.height,
        child: Stack(
          children: [
            Positioned.fill(child: _buildStage(area)),
            // 字幕压在画面上、手势层之下：不吃触摸，也不能挡倍速/亮度的滑动
            Positioned.fill(child: _buildSubtitleLayer(area)),
            // 起播/失败时 _buildStageContent 自己已经有提示，别叠两个圈
            if (_initialized && !_hasError && _busyIndicator)
              Positioned.fill(child: IgnorePointer(child: _buildSeekBusy())),
            if (interactive) _buildGestureLayer(onTap: _toggleFullscreen),
            if (interactive && _gestureActive)
              Positioned.fill(child: IgnorePointer(child: _buildGestureHud())),
          ],
        ),
      ),
    );
  }

  /// 画面区域：外层定尺寸，内部由 `_buildStageContent` 决定内容怎么放
  Widget _buildStage(Size area) {
    return SizedBox(
      width: area.width,
      height: area.height,
      child: _buildStageContent(),
    );
  }

  Widget _buildStageContent() {
    if (_hasError) {
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _parseFailed ? '解析接口没能取到播放地址' : '播放失败，请更换视频源或线路',
                  style: const TextStyle(color: Colors.white70),
                  textAlign: TextAlign.center,
                ),
                if (_lastError != null) ...[
                  const SizedBox(height: 12),
                  Text(_lastError!,
                      style: const TextStyle(color: Colors.white38, fontSize: 12),
                      textAlign: TextAlign.center,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis),
                ],
                const SizedBox(height: 16),
                if (_parseFailed)
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _retryParse,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('重试'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _playWithoutParse,
                        icon: const Icon(Icons.link_off, size: 18),
                        label: const Text('跳过解析直接播放'),
                      ),
                    ],
                  )
                else
                  ElevatedButton.icon(
                    onPressed: _openExternalFromError,
                    icon: const Icon(Icons.open_in_new),
                    label: const Text('用外部播放器打开'),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    if (_resolving) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(height: 14),
              Text(
                '正在通过解析接口取播放地址…',
                style: TextStyle(color: Colors.white70, fontSize: 12.5),
              ),
            ],
          ),
        ),
      );
    }
    if (!_initialized) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final natural = _naturalAspectRatio;
    // ① 纹理先铺进一个「视频原始方向」的盒子里；开了「交换宽高」就把整个盒子转 90°，
    //    这才是真的把宽高对调 —— 只改画框形状那是拉伸，不是交换。
    //
    // ⚠️ 桌面端切换窗口形状（全屏 / 画中画）时会先把 `Texture` 摘掉、换成同尺寸的
    //    黑盒子（见 `_detachVideoForWindowChange`）：Windows 上 fvp 走 D3D11 共享
    //    纹理，视频出帧时改窗口尺寸会让引擎重建渲染表面与插件纹理回调互等而死锁。
    Widget surface = _windowSwitching
        ? SizedBox(width: natural * 1000, height: 1000)
        : SizedBox(
            width: natural * 1000,
            height: 1000,
            child: VideoPlayer(_controller),
          );
    if (_flip) {
      surface = RotatedBox(quarterTurns: 1, child: surface);
    }

    // ②「画面比例」：把纹理装进目标形状的盒子。自适应时目标形状就是视频原始形状，
    //    这一步等价于不变形。
    final ratio = _displayAspectRatio;
    final shape = ratio >= 1
        ? Size(ratio * 1000, 1000)
        : Size(1000, 1000 / ratio);
    final shaped = SizedBox(
      width: shape.width,
      height: shape.height,
      child: FittedBox(
        fit: BoxFit.fill,
        clipBehavior: Clip.hardEdge,
        child: surface,
      ),
    );

    // ③「画面大小」：把这个形状盒子放进画面区域。区域形状由 `_stageAreaSize` 决定，
    //    所以 contain / cover / fill 才会呈现出真正不同的结果。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // 双击暂停 / 继续（单击不再触发，避免误触）
      onDoubleTap: _togglePlay,
      child: ClipRect(
        child: FittedBox(
          fit: _scaleMode.fit,
          clipBehavior: Clip.hardEdge,
          child: shaped,
        ),
      ),
    );
  }

  /// 竖屏控制面板（放在画面下方，跟主题色）
  Widget _buildControlPanel() {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildProgressRow(),
            _buildButtonRow(),
            if (_screenPanelOpen) _buildScreenPanel(),
            if (_speedPanelOpen) _buildSpeedPanel(),
            const Divider(height: 1),
          ],
        );
      },
    );
  }

  /// 全屏控制层（浮在画面上，白色前景 + 底部渐变保证可读）
  Widget _buildOverlayControls() {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x00000000), Color(0xCC000000)],
            ),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildProgressRow(),
                _buildButtonRow(),
                if (_screenPanelOpen) _buildScreenPanel(),
                if (_speedPanelOpen) _buildSpeedPanel(),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 进度条独占一行。
  ///
  /// 用自绘的 `_ProgressSlider` 代替官方的 `VideoProgressIndicator`：后者内部固定用
  /// `LinearProgressIndicator`（minHeight 只有 4），条子细得几乎点不中，只能靠
  /// padding 撑触摸区。现在「条子粗细」「触摸高度」「手柄大小」三个尺寸分开控制，
  /// 全屏整体放大一圈，手指容易瞄。
  Widget _buildProgressRow() {
    final value = _controller.value;
    // 深色（含全屏深色视频底）下轨道用浅色，否则黑底黑条看不见；
    // 浅色模式沿用深色半透明轨道，叠在浅色控制面板上才看得清。
    final darkTrack =
        _fullscreen || Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      child: Row(
        children: [
          Expanded(
            child: _ProgressSlider(
              controller: _controller,
              barHeight: _fullscreen ? 10 : 6,
              touchHeight: _fullscreen ? 48 : 36,
              thumbSize: _fullscreen ? 20 : 14,
              playedColor: _accent,
              bufferedColor: darkTrack
                  ? const Color(0x80FFFFFF)
                  : const Color(0x40000000),
              backgroundColor: darkTrack
                  ? const Color(0x33FFFFFF)
                  : const Color(0x1F000000),
              // 跳出去之后在画面中央转圈，直到 position 追上目标
              onSeekCommitted: _beginSeekBusy,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '${_fmt(value.position)} / ${_fmt(value.duration)}',
            style: TextStyle(fontSize: 12, color: _fgDim),
          ),
        ],
      ),
    );
  }

  Widget _buildButtonRow() {
    final value = _controller.value;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: [
          _controlButton(
            icon: value.isPlaying
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded,
            label: value.isPlaying ? '暂停' : '播放',
            onTap: () =>
                value.isPlaying ? _controller.pause() : _controller.play(),
          ),
          // 下一集：仅多集视频显示，放在播放/暂停右边
          if (_playList.length > 1)
            _controlButton(
              icon: Icons.skip_next_rounded,
              label: '下一集',
              onTap: _playNextEpisode,
            ),
          // 「画面」：比例 + 大小合并成一个入口。前者决定「画面变成什么形状」，
          // 后者决定「这个形状怎么塞进画面区域」，是同一件事的两步；拆成两个按钮
          // 摆出来经常是同一个效果，用户会以为功能重复。设过非默认值时按钮常亮，
          // 跟倍速按钮一个套路，一眼能看出「现在画面被调过」。
          _controlButton(
            icon: Icons.aspect_ratio_rounded,
            label: '画面',
            active: _screenPanelOpen ||
                _aspect.ratio != null ||
                _flip ||
                _scaleMode.key != PlayerScales.all.first.key,
            onTap: () => setState(() {
              _screenPanelOpen = !_screenPanelOpen;
              _speedPanelOpen = false;
            }),
          ),
          _controlButton(
            icon: Icons.speed_rounded,
            label: _speed == 1.0 ? '倍速' : '${_fmtSpeed(_speed)}×',
            // 非原速时常亮，用户一眼能看到「现在不是 1 倍速在放」
            active: _speedPanelOpen || _speed != 1.0,
            onTap: () => setState(() {
              _speedPanelOpen = !_speedPanelOpen;
              _screenPanelOpen = false;
            }),
          ),
          // 字幕：开着的时候常亮，一眼能看出当前挂了外挂字幕
          _controlButton(
            icon: Icons.subtitles_outlined,
            label: '字幕',
            active: _subtitle != null,
            onTap: _openSubtitleSheet,
          ),
          // 收藏按钮的显隐按「屏幕够不够宽」来定：
          // - 竖屏播放页：显示；
          // - 横屏全屏：宽度充足，显示；
          // - **竖屏全屏**（9:16 竖版视频全屏）：屏幕窄、按钮已经挤成一条缝，隐藏。
          if (!_fullscreen || _landscapeNow)
            _controlButton(
              icon: context.watch<AppState>().isStarred(_recordKey)
                  ? Icons.star_rounded
                  : Icons.star_border_rounded,
              label: context.watch<AppState>().isStarred(_recordKey)
                  ? '已收藏'
                  : '收藏',
              tint: context.watch<AppState>().isStarred(_recordKey)
                  ? const Color(0xFFFF4445)
                  : null,
              onTap: _toggleStar,
            ),
          _controlButton(
            icon: Icons.picture_in_picture_rounded,
            label: '画中画',
            onTap: _enterPip,
          ),
          // 单集也可能有多条线路（聚合站常见），所以线路多于一条时也要给入口
          if (_playList.length > 1 || _lines.length > 1)
            _controlButton(
              icon: Icons.playlist_play_rounded,
              label: '选集',
              onTap: _showEpisodePicker,
            ),
          // 全屏才有意义：竖屏页面本身被锁在竖屏
          if (_fullscreen)
            _controlButton(
              icon: _landscapeNow
                  ? Icons.stay_current_portrait_rounded
                  : Icons.stay_current_landscape_rounded,
              label: _landscapeNow ? '切竖屏' : '切横屏',
              onTap: _rotateFullscreen,
            ),
          _controlButton(
            icon: _isDesktop && !_fullscreen
                ? Icons.crop_free_rounded
                : (_fullscreen
                    ? Icons.fullscreen_exit_rounded
                    : Icons.fullscreen_rounded),
            label: _fullscreen
                ? '退出全屏'
                : (_isDesktop ? '填满' : '全屏'),
            onTap: _toggleFullscreen,
          ),
          // 桌面端独有：真正把窗口铺满整个屏幕（无边框、盖任务栏），区别于上面的
          // 「填满」(仅视频铺满应用窗口)。移动端系统级全屏已足够，不显示。
          if (_isDesktop)
            _controlButton(
              icon: _nativeFullscreen
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              label: _nativeFullscreen ? '退出全屏' : '全屏',
              onTap: _toggleNativeFullscreen,
            ),
        ],
      ),
    );
  }

  /// 画面面板：比例 + 大小两段合在一个面板里。
  ///
  /// 以前是两个入口，但它们只是「先把画面裁成某个形状」和「再把这个形状塞进区域」
  /// 两步，拆开点来点去常常得到同一个观感，所以合并；面板里仍旧分段，
  /// 免得用户不知道哪几个 chip 是一组。
  Widget _buildScreenPanel() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildPanel(
          title: _aspect.ratio == null
              ? '画面比例 · 自适应（跟随视频原始比例）'
              : '画面比例 · ${_aspect.label}（画面会变成该形状）',
          bottom: 6,
          children: [
            for (final option in PlayerAspects.all)
              _buildChip(
                label: option.label,
                selected: option.key == _aspect.key,
                onTap: () => _selectAspect(option),
              ),
            // 自定义比例：自己填宽高（如 21 : 9），选过一次会被记住
            _buildChip(
              label: _aspect.key == PlayerAspects.customKey
                  ? '自定义 ${_aspect.label}'
                  : '自定义…',
              selected: _aspect.key == PlayerAspects.customKey,
              onTap: _editCustomAspect,
            ),
            // 少数源上报的分辨率方向与实际画面相反（竖屏视频被当成横屏），
            // 用这个一键把宽高对调；选择会被记住
            _buildChip(
              label: '⇄ 交换宽高',
              selected: _flip,
              onTap: _toggleFlip,
            ),
          ],
        ),
        _buildPanel(
          title: '画面大小 · ${_scaleMode.desc}',
          children: [
            for (final option in PlayerScales.all)
              _buildChip(
                label: option.label,
                selected: option.key == _scaleMode.key,
                onTap: () => _selectScale(option),
              ),
          ],
        ),
      ],
    );
  }

  /// 倍速档位面板（竖屏 / 全屏共用）
  Widget _buildSpeedPanel() {
    return _buildPanel(
      title: '播放速度 · 当前 ${_fmtSpeed(_speed)}×',
      children: [
        for (final option in _kSpeedOptions)
          _buildChip(
            label: option == 1.0 ? '1.0× 原速' : '${_fmtSpeed(option)}×',
            selected: option == _speed,
            onTap: () => _selectSpeed(option),
          ),
      ],
    );
  }

  Widget _buildPanel({
    required String title,
    required List<Widget> children,
    double bottom = 10,
  }) {
    return Padding(
      padding: EdgeInsets.fromLTRB(12, 2, 12, bottom),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: TextStyle(fontSize: 11, color: _fgDim)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: children),
        ],
      ),
    );
  }

  Widget _buildChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? _accent : Colors.transparent,
          border: Border.all(color: selected ? _accent : _borderColor),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: selected ? Colors.white : _fg,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  /// 等宽的控制按钮：图标 + 文字，选中态用主题蓝
  Widget _controlButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
    Color? tint,
  }) {
    final color = tint ?? (active ? _accent : _fg);
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 22, color: color),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: color,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInfo() {
    final detail = _detail;
    if (detail == null) {
      return const SizedBox.shrink();
    }
    return SingleChildScrollView(
      // 底部避开系统手势条，否则最后一行会被小白条压住
      padding: EdgeInsets.fromLTRB(24, 12, 24, 24 + _bottomInset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            detail.name,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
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
          const SizedBox(height: 10),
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
              child: Text('简介: ${detail.des}'),
            ),
          const SizedBox(height: 18),
          _buildPlaybackInfo(),
        ],
      ),
    );
  }

  /// 播放信息诊断块。
  /// 排查「画面被拉伸」时看这里：把「上报尺寸」和「实际显示」比一比，
  /// 就能判断是视频源给的比例不对（两者方向相反），还是渲染的问题。
  Widget _buildPlaybackInfo() {
    final value = _controller.value;
    final size = value.size;
    final screen = MediaQuery.of(context).size;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.info_outline, size: 14, color: _fgDim),
              const SizedBox(width: 6),
              Text(
                '播放信息',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: _fgDim,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '上报尺寸     ${size.width.toStringAsFixed(0)} × ${size.height.toStringAsFixed(0)}\n'
            '上报比例     ${_describeRatio(_naturalAspectRatio)}\n'
            '实际显示     ${_describeRatio(_displayAspectRatio)}${_flip ? '（已交换宽高）' : ''}\n'
            '旋转修正     ${value.rotationCorrection}°\n'
            '画面比例     ${_aspect.label}　画面大小　${_scaleMode.label}\n'
            '屏幕尺寸     ${screen.width.toStringAsFixed(0)} × ${screen.height.toStringAsFixed(0)}\n'
            'Android API  ${_sdkInt == 0 ? '读取中…' : _sdkInt}',
            style: TextStyle(fontSize: 11, height: 1.7, color: _fgDim),
          ),
        ],
      ),
    );
  }

  static String _describeRatio(double ratio) {
    if (!ratio.isFinite || ratio <= 0) return '—';
    return '${ratio.toStringAsFixed(3)}（${ratio >= 1 ? '横' : '竖'}）';
  }

  // --------------------------------------------------------------------------
  // 配色：全屏是深色底，用白色前景；竖屏跟随主题
  // --------------------------------------------------------------------------

  Color get _fg =>
      _fullscreen ? Colors.white : Theme.of(context).colorScheme.onSurface;

  Color get _fgDim => _fullscreen
      ? Colors.white70
      : Theme.of(context).colorScheme.onSurfaceVariant;

  Color get _borderColor => _fullscreen
      ? Colors.white38
      : Theme.of(context).colorScheme.outlineVariant;

  /// 倍速显示：去掉多余的零（0.50 → 0.5、1.00 → 1、1.25 → 1.25）。
  static String _fmtSpeed(double speed) {
    final text = speed.toStringAsFixed(2);
    return text
        .replaceAll(RegExp(r'0+$'), '')
        .replaceAll(RegExp(r'\.$'), '');
  }

  static String _fmt(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (d.inHours > 0) {
      return '${d.inHours}:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }
}

/// 自绘进度条：可拖动 / 可点击跳转，带已缓冲区间和圆形手柄。
///
/// 与官方 `VideoProgressIndicator` 的区别（也是换掉它的原因）：
/// `barHeight`（条子粗细）、`touchHeight`（触摸区域高度）、`thumbSize`（手柄直径）
/// 三个尺寸完全独立，条子能做得足够粗、触摸区足够高，全屏时手指不容易点偏。
///
/// 手柄圆心沿着「左内缩 thumbSize/2 ~ 右内缩 thumbSize/2」的轨道移动，
/// 所以 fraction = 0 / 1 时手柄刚好贴住两端，不会被裁掉。
class _ProgressSlider extends StatefulWidget {
  const _ProgressSlider({
    required this.controller,
    required this.barHeight,
    required this.touchHeight,
    required this.thumbSize,
    required this.playedColor,
    required this.bufferedColor,
    required this.backgroundColor,
    this.onSeekCommitted,
  });

  final VideoPlayerController controller;
  final double barHeight;
  final double touchHeight;
  final double thumbSize;
  final Color playedColor;
  final Color bufferedColor;
  final Color backgroundColor;

  /// 真正发起过一次跳转后回调目标位置，用来在画面中央显示等待提示。
  final ValueChanged<Duration>? onSeekCommitted;

  @override
  State<_ProgressSlider> createState() => _ProgressSliderState();
}

class _ProgressSliderState extends State<_ProgressSlider> {
  /// 拖动 / 点击过程中手指对应的进度（0~1）。
  /// 非 null 时优先显示它，避免 `seekTo` 生效前的跳回；位置追上目标后自动交回。
  double? _pending;

  /// `_pending` 的生效时刻，用于兜底清除（seek 失败时 position 永远追不上）
  DateTime? _pendingAt;

  /// 拖动前是否在播放，抬手时恢复
  bool _wasPlaying = false;

  VideoPlayerController get _controller => widget.controller;

  double get _durationMs => _controller.value.duration.inMilliseconds.toDouble();

  double get _fraction {
    final total = _durationMs;
    final pending = _pending;
    if (pending != null) {
      // seek 失败或超时：不能一直停在手指位置上
      final since = _pendingAt;
      if (since != null &&
          DateTime.now().difference(since) > const Duration(seconds: 6)) {
        _pending = null;
        _pendingAt = null;
      } else if (total > 0) {
        final target = total * pending;
        final pos = _controller.value.position.inMilliseconds.toDouble();
        // 位置已经追上手动目标 → 交回真实进度（两者此时相等，不会跳变）
        if ((pos - target).abs() > 900) return pending;
        _pending = null;
        _pendingAt = null;
      } else {
        return pending;
      }
    }
    if (total <= 0) return 0;
    return (_controller.value.position.inMilliseconds / total)
        .clamp(0.0, 1.0)
        .toDouble();
  }

  double get _bufferedFraction {
    final total = _durationMs;
    if (total <= 0) return 0;
    var maxEnd = 0.0;
    for (final range in _controller.value.buffered) {
      final end = range.end.inMilliseconds.toDouble();
      if (end > maxEnd) maxEnd = end;
    }
    return (maxEnd / total).clamp(0.0, 1.0).toDouble();
  }

  double _fractionAt(double dx, double trackWidth) =>
      ((dx - widget.thumbSize / 2) / trackWidth).clamp(0.0, 1.0).toDouble();

  /// 只更新进度条显示，不真跳 —— 见 [_commit]。
  void _track(double dx, double trackWidth) {
    final value = _controller.value;
    if (!value.isInitialized) return;
    final total = _durationMs;
    if (total <= 0 || trackWidth <= 0) return;
    setState(() {
      _pending = _fractionAt(dx, trackWidth);
      _pendingAt = DateTime.now();
    });
  }

  /// 真正发起跳转。拖动过程**不跳**，抬手才跳一次：
  /// HLS 每次 seek 都要重新拉分片，边拖边 seek 会在几秒内打出十几个分片请求，
  /// 反而让抬手后的等待更久（而且拖动时画面本来就暂停着，跳了也看不见）。
  void _commit(double fraction) {
    final total = _durationMs;
    if (total <= 0) return;
    final target = Duration(milliseconds: (total * fraction).round());
    _controller.seekTo(target);
    widget.onSeekCommitted?.call(target);
  }

  void _onDragStart(double dx, double trackWidth) {
    if (!_controller.value.isInitialized) return;
    _wasPlaying = _controller.value.isPlaying;
    // 拖动期间先暂停，抬手再续播，跟官方 scrubber 行为一致
    if (_wasPlaying) _controller.pause();
    _track(dx, trackWidth);
  }

  void _finishSeek() {
    final pending = _pending;
    if (pending != null) _commit(pending);
    final value = _controller.value;
    if (_wasPlaying && value.position != value.duration) {
      _controller.play();
    }
    _wasPlaying = false;
  }

  /// 点击被拖动手势接管时调用：丢弃这次点击的预览，不发起跳转
  /// （否则「点一下再拖」会先白白 seek 一次）。
  void _abortSeek() {
    _pending = null;
    _pendingAt = null;
    final value = _controller.value;
    if (_wasPlaying && value.position != value.duration) {
      _controller.play();
    }
    _wasPlaying = false;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final trackWidth =
            (width - widget.thumbSize).clamp(0.0, width).toDouble();
        final fraction = _fraction;
        final buffered = _bufferedFraction;
        final barTop = (widget.touchHeight - widget.barHeight) / 2;
        final thumbTop = (widget.touchHeight - widget.thumbSize) / 2;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          // 点一下就跳到该位置；按住拖动只跟进度条，抬手才真跳
          onTapDown: (d) => _track(d.localPosition.dx, trackWidth),
          onTapUp: (_) => _finishSeek(),
          onTapCancel: _abortSeek,
          onHorizontalDragStart: (d) =>
              _onDragStart(d.localPosition.dx, trackWidth),
          onHorizontalDragUpdate: (d) => _track(d.localPosition.dx, trackWidth),
          onHorizontalDragEnd: (_) => _finishSeek(),
          onHorizontalDragCancel: _finishSeek,
          child: SizedBox(
            width: width,
            height: widget.touchHeight,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: widget.thumbSize / 2,
                  right: widget.thumbSize / 2,
                  top: barTop,
                  height: widget.barHeight,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(widget.barHeight / 2),
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: ColoredBox(color: widget.backgroundColor),
                        ),
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: trackWidth * buffered,
                          child: ColoredBox(color: widget.bufferedColor),
                        ),
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: trackWidth * fraction,
                          child: ColoredBox(color: widget.playedColor),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: trackWidth * fraction,
                  top: thumbTop,
                  width: widget.thumbSize,
                  height: widget.thumbSize,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: widget.playedColor,
                      shape: BoxShape.circle,
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x4D000000),
                          blurRadius: 4,
                          offset: Offset(0, 1),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
