import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../models/video.dart';
import '../utils/app_colors.dart';
import '../utils/cover_cache.dart';
import '../utils/image_cache.dart';
import '../utils/image_headers.dart';
import '../utils/poster_ratio.dart';

/// 海报封面：纯图（CachedNetworkImage），支持来源角标与占位/错误态。
///
/// [VideoCard] 与收藏/历史页的 [RecordCard] 共用，保证封面观感完全一致。
class PosterCover extends StatelessWidget {
  final String pic;
  final bool isDark;
  final String? sourceLabel;
  final int memCacheWidth;

  const PosterCover({
    super.key,
    required this.pic,
    required this.isDark,
    this.sourceLabel,
    this.memCacheWidth = 480,
  });

  @override
  Widget build(BuildContext context) {
    final bgColor = isDark ? AppColors.darkSurface : const Color(0xFFEDEDED);
    final iconColor = isDark ? AppColors.darkCoverIcon : const Color(0xFFC0C4CC);
    final Widget image;
    if (pic.isEmpty) {
      image = ColoredBox(
        color: bgColor,
        child: Center(child: Icon(Icons.movie, color: iconColor)),
      );
    } else {
      // ① 先问「这张图本地有没有文件」。命中就用 Image.file **同步**画出来 ——
      //    冷启动第一帧直接是海报，不再先转一圈再变图。
      // ② 没命中（首次浏览 / 刚清了缓存）才走 CachedNetworkImage，它异步下载后
      //    由 ImagePrefetch 把真实路径写进 CoverCache，下次启动就归到 ①。
      final localPath = CoverCache.pathOf(pic);
      if (localPath == null) {
        image = _buildNetwork(bgColor, iconColor);
      } else {
        // 顺手量一下海报原始比例（只读文件头），供瀑布流用；已量过会立即返回
        unawaited(PosterRatio.measureFromFile(pic, localPath));
        image = Image.file(
          File(localPath),
          fit: BoxFit.cover,
          filterQuality: FilterQuality.low,
          cacheWidth: memCacheWidth,
          errorBuilder: (_, __, ___) {
            // 索引里的文件被外部删掉或写坏了：丢掉这条，就地退回网络加载，
            // 用户不会看到破图，下次也不会再 stat 这个坏路径。
            CoverCache.forget(pic);
            return _buildNetwork(bgColor, iconColor);
          },
        );
      }
    }
    final label = sourceLabel;
    if (label == null || label.isEmpty) return image;
    // 来源角标：贴在海报左上角
    return Stack(
      children: [
        Positioned.fill(child: image),
        Positioned(
          left: 0,
          top: 0,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            color: Colors.black45,
            constraints: const BoxConstraints(maxWidth: 120),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                height: 1.2,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 网络加载兜底（本地没有缓存文件时）
  Widget _buildNetwork(Color bgColor, Color iconColor) {
    return CachedNetworkImage(
      imageUrl: pic,
      cacheManager: AppImageCache.instance,
      // 采集站的图床普遍开着防盗链，缺 UA / 源站 Referer 会直接 403（或者干脆
      // 连不上），表现就是「别的播放器有海报、这里一片空」。详见 [ImageHeaders]。
      httpHeaders: ImageHeaders.of(pic),
      fit: BoxFit.cover,
      filterQuality: FilterQuality.low,
      // 限制内存解码尺寸：海报原图往往 600×900+，卡片只显示 ~150dp 宽，
      // 解码到 480px 宽足够清晰，能大幅降低内存占用与首屏解码耗时，滚动更跟手。
      memCacheWidth: memCacheWidth,
      imageBuilder: (context, imageProvider) {
        // 拿内部 provider 再 resolve 一次读真实像素尺寸，供瀑布流按原比例排版。
        // 这里与下面 Image 用的是**同一个 provider**（同一个 ImageCache 条目），
        // 所以不会重复下载、也不会重复解码。
        _probeRatio(imageProvider);
        return Image(
          image: imageProvider,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.low,
          frameBuilder: (context, child, frame, wasSync) {
            if (wasSync) return child;
            // 自定义 imageBuilder 后 CachedNetworkImage 自带的 fadeInDuration
            // 不再生效，这里补一个同样的淡入，观感与改动前一致。
            return AnimatedOpacity(
              opacity: frame == null ? 0 : 1,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
              child: child,
            );
          },
        );
      },
      placeholder: (_, __) => ColoredBox(
        color: bgColor,
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      ),
      errorWidget: (_, __, ___) => ColoredBox(
        color: bgColor,
        child: Center(child: Icon(Icons.broken_image, color: iconColor)),
      ),
    );
  }

  /// 图片解码完成后把「宽 / 高」记进 [PosterRatio]，供瀑布流重排。
  ///
  /// 同一 URL 只探测一次；失败（图片挂了）也会放开标记，下次还能再试。
  void _probeRatio(ImageProvider provider) {
    if (!PosterRatio.beginProbe(pic)) return;
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    var done = false;
    void finish() {
      if (done) return;
      done = true;
      PosterRatio.endProbe(pic);
      // 图片可能已在缓存里、回调是同步发生的，此时不能直接移除自己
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
}

/// 首页卡片：封面 + 片名 + 分类/备注/年份（图上文下）。
///
/// 卡片布局在横 / 竖模式下相同，区别只在于网格给的宽高比：
/// 竖向 = 竖版海报比例；横向 = 横版（约 16:9）海报比例。
class VideoCard extends StatelessWidget {
  final Video video;
  final VoidCallback onTap;

  /// 长按卡片：首页用来「按片名直接进搜索」。null 则不挂手势，
  /// 收藏 / 历史页的 [RecordCard] 有自己的长按菜单，不受这里影响。
  final VoidCallback? onLongPress;

  /// 来源角标（全站搜索时显示站点名），null 则不显示
  final String? sourceLabel;

  /// 封面解码内存尺寸（按网格列宽自适应，平板大屏更低以省 GPU 纹理内存）
  final int memCacheWidth;

  /// 封面「宽 / 高」比例。
  ///
  /// - 网格模式传 null：封面用 [Expanded] 撑满卡片剩余高度（网格已把整张卡的
  ///   宽高比算死了）。
  /// - 瀑布流传实测比例：封面用 [AspectRatio] 定高，卡片高度随各张海报自然不等，
  ///   比例准确时 `BoxFit.cover` 不会裁掉任何一条边。
  final double? coverRatio;

  const VideoCard({
    super.key,
    required this.video,
    required this.onTap,
    this.onLongPress,
    this.sourceLabel,
    this.memCacheWidth = 480,
    this.coverRatio,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return Card(
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.all(6),
      // 底色交给 CardTheme（深色下是纯黑），这里不再写死
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (coverRatio != null)
              AspectRatio(
                aspectRatio: coverRatio!,
                child: SizedBox(
                  width: double.infinity,
                  child: _buildCover(isDark),
                ),
              )
            else
              Expanded(
                child: SizedBox(
                  width: double.infinity,
                  child: _buildCover(isDark),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: Text(
                video.name.isEmpty ? '未知' : video.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
              child: _buildMetaRow(theme, isDark),
            ),
          ],
        ),
      ),
    );
  }

  /// 分类 + 备注 + 年份
  Widget _buildMetaRow(ThemeData theme, bool isDark) {
    final subColor = isDark ? AppColors.darkSubText : AppColors.lightSubText;
    return Row(
      children: [
        Expanded(
          child: Text(
            video.type.isEmpty ? '其他' : video.type,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: subColor),
          ),
        ),
        if (video.note.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(left: 4),
            padding:
                const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF2A1416) : const Color(0xFFFFF1F0),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text(
              video.note,
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: const Color(0xFFFF4445)),
            ),
          ),
        const SizedBox(width: 4),
        Text(
          video.year,
          style: theme.textTheme.bodySmall?.copyWith(color: subColor),
        ),
      ],
    );
  }

  Widget _buildCover(bool isDark) {
    // 封面逻辑抽到 PosterCover，与收藏/历史页的 RecordCard 共用
    return PosterCover(
      pic: video.pic,
      isDark: isDark,
      sourceLabel: sourceLabel,
      memCacheWidth: memCacheWidth,
    );
  }
}
