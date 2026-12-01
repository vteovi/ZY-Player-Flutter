import 'dart:async';

import 'package:flutter/services.dart';

/// 一次「画面尺寸变化」推送。
class VideoSizeUpdate {
  const VideoSizeUpdate({
    required this.playerId,
    required this.width,
    required this.height,
  });

  final int playerId;
  final int width;
  final int height;

  double get aspectRatio => height <= 0 ? 0 : width / height;
}

/// 画面尺寸监听（Android 侧 ExoPlayer 推过来的真实解码尺寸）。
///
/// 为什么需要它：`video_player` 只在第一帧时上报一次宽高，
/// `VideoPlayerValue.size`（进而 `aspectRatio`）此后不再变化。遇到
/// 「16:9 片头广告 + 9:16 正片」拼在同一路 HLS 里的源，正片会被按广告的
/// 比例布局 → 画面横向拉长。
///
/// 这里订阅 `com.zy.player/video_size_events`（见
/// `third_party/video_player_android` 的 `VideoSizeEvents.java`），
/// 拿到每次分辨率切换后的真实宽高。
///
/// 非 Android 平台（Windows 走 fvp）没有这条通道，监听会以
/// `MissingPluginException` 结束，播放页继续用初帧比例，属于正常降级。
class VideoSizeWatcher {
  VideoSizeWatcher._();

  static const String _channelName = 'com.zy.player/video_size_events';

  static final StreamController<VideoSizeUpdate> _controller =
      StreamController<VideoSizeUpdate>.broadcast();
  static bool _started = false;

  static void _ensureStarted() {
    if (_started) return;
    _started = true;
    try {
      const EventChannel(_channelName).receiveBroadcastStream().listen(
        (dynamic event) {
          if (event is! Map) return;
          final id = (event['playerId'] as num?)?.toInt();
          final width = (event['width'] as num?)?.toInt();
          final height = (event['height'] as num?)?.toInt();
          if (id == null || width == null || height == null) return;
          if (width <= 0 || height <= 0) return;
          _controller.add(
            VideoSizeUpdate(playerId: id, width: width, height: height),
          );
        },
        onError: (Object _) {
          // 通道不可用（非 Android 平台）时静默降级：播放页继续用初帧比例
        },
      );
    } catch (_) {
      // 个别平台在 listen 阶段就同步抛 MissingPluginException，同样按降级处理
    }
  }

  /// 监听某个播放器实例的画面尺寸；`playerId` 取 `VideoPlayerController.playerId`。
  static Stream<VideoSizeUpdate> watch(int playerId) {
    _ensureStarted();
    return _controller.stream.where((update) => update.playerId == playerId);
  }
}
