// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// NOTE(zy-player): 与 Flutter 官方 video_player_android 并列的一条侧信道：
// 把 ExoPlayer 的「画面尺寸变化」实时推给 Dart。
//
// 官方插件只在第一次 STATE_READY 时发一次 initialized 事件（带当时的宽高），
// 之后不管分辨率怎么变都不再通知；Dart 侧 VideoPlayerValue.size 也就永远停在
// 第一段视频的尺寸上。遇到「16:9 片头广告接 9:16 正片」这种同一路流中途换源的情况，
// Flutter 会继续用广告的比例布局，而纹理本身已经变成竖屏尺寸，画面就被横向拉伸。
//
// 与 `com.zy.player/video_network_stats` 一样，单开一条通道，不动 Pigeon 生成物。

package io.flutter.plugins.videoplayer;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import java.util.HashMap;
import java.util.Map;

/** 画面尺寸变化的广播通道（所有播放器实例共用一条，payload 里带 playerId）。 */
public final class VideoSizeEvents {
  public static final String CHANNEL_NAME = "com.zy.player/video_size_events";

  @Nullable private static EventChannel channel;
  @Nullable private static EventChannel.EventSink sink;

  private VideoSizeEvents() {}

  public static void register(@NonNull BinaryMessenger messenger) {
    unregister();
    channel = new EventChannel(messenger, CHANNEL_NAME);
    channel.setStreamHandler(
        new EventChannel.StreamHandler() {
          @Override
          public void onListen(Object arguments, EventChannel.EventSink events) {
            sink = events;
          }

          @Override
          public void onCancel(Object arguments) {
            sink = null;
          }
        });
  }

  public static void unregister() {
    if (channel != null) {
      channel.setStreamHandler(null);
      channel = null;
    }
    sink = null;
  }

  /** 推送某个播放器当前的解码尺寸（已按显示方向修正）。 */
  public static void send(long playerId, int width, int height) {
    final EventChannel.EventSink events = sink;
    if (events == null || width <= 0 || height <= 0) {
      return;
    }
    final Map<String, Object> payload = new HashMap<>();
    payload.put("playerId", playerId);
    payload.put("width", width);
    payload.put("height", height);
    events.success(payload);
  }
}
