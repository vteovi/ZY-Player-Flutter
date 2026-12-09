import 'dart:io';

import 'package:fvp/fvp.dart' as fvp;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'pages/main_page.dart';
import 'providers/app_state.dart';
import 'services/boot_snapshot.dart';
import 'utils/app_colors.dart';
import 'utils/constants.dart';
import 'utils/cover_cache.dart';
import 'utils/poster_ratio.dart';
import 'widgets/perf_hud.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    // Windows 桌面播放：fvp（内置 FFmpeg，支持 HLS/m3u8）实现 video_player
    // 平台接口；仅注册 Windows，Android 仍走 fork 的 ExoPlayer 实现。
    //
    // ⚠️ 千万不要给 fvp 设 `maxWidth` / `maxHeight`。曾经按屏幕物理像素封顶，
    // 想省掉「4K 源每帧搬整张纹理」的开销，实测**反而更卡**（约每 2 秒顿一次）：
    // 那两个参数不是画布裁剪，而是要求 libmdk 把每一帧缩放到目标尺寸，多出一道
    // 逐帧缩放工序，比原来「整张纹理交给 Flutter 缩一次」更贵。
    // 想省带宽只能换播放器（media_kit/mpv 有 display-resample），不能靠这里。
    fvp.registerWith(options: {
      'platforms': ['windows'],
      // ⚠️ MDK 默认缓冲区间是 [1000, 4000] ms（见 mdk-sdk Player-APIs：
      // maxMs 默认 4000，文档原话「建议设大，不影响延迟」）。采集站的 m3u8
      // 常见 2 秒一片，4 秒上限只装得下两片，网速稍有波动就会在**分片边界**
      // 等下载 —— 表现就是每隔两秒卡一下、画面不显示加载、卡完继续播。
      // 把上限放到 20 秒让它提前预取。
      //
      // minMs 从 2 秒降到 0.5 秒：这个值是「队列空了之后，要缓冲够多久才继续
      // 出帧」。而**每次 seek 都会把队列清空**，所以它同时是「跳转后黑屏多久」
      // 的下限 —— 2 秒的起播门槛会让每次跳进度都白等两秒。0.5 秒足够扛住抖动，
      // 又不会把跳转拖长；网速差的场景由 20 秒的 maxMs 预取兜底。
      'player': {'buffer': '500+20000'},
    });
    // 封面缓存（flutter_cache_manager）底层 sqflite 官方无 Windows 实现，
    // 切到 FFI（sqlite3）工厂。
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  // 这两份都是几十 KB 的小 json，合起来通常是几十毫秒，但换来的是**首帧就有
  // 内容**：封面路径索引让海报直接读本地文件，首屏快照让站点 / 分类 / 片单
  // 在第一帧就铺得出来，不必先空白一两秒等异步链路走完。
  // 并行读，别串行等两次。
  await Future.wait([CoverCache.load(), BootSnapshot.load(), PosterRatio.load()]);
  runApp(const ZyPlayerApp());
}

class ZyPlayerApp extends StatelessWidget {
  const ZyPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) => AppState()..bootstrap(),
      child: const _AppRoot(),
    );
  }
}

/// 监听配置里的主题模式，实时切换浅色 / 深色 / 跟随系统
class _AppRoot extends StatelessWidget {
  const _AppRoot();

  static const _themeModeMap = {
    'system': ThemeMode.system,
    'light': ThemeMode.light,
    'dark': ThemeMode.dark,
  };

  @override
  Widget build(BuildContext context) {
    final mode = context.watch<AppState>().config.themeMode;
    return MaterialApp(
      title: AppConstants.appName,
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      themeMode: _themeModeMap[mode] ?? ThemeMode.system,
      // 性能浮层挂在 Navigator 外层，这样播放页、弹窗、全屏都盖得到；
      // 默认不显示（开关见 设置 → 关于 → 长按「版本更新」）。
      builder: (context, child) => Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(
          fit: StackFit.expand,
          children: [
            child ?? const SizedBox.shrink(),
            const PerfHudOverlay(),
          ],
        ),
      ),
      // 直接进主页：原生 LaunchTheme 已是纯色背景（drawable-v21 跟随系统深浅），
      // 去掉 Flutter 层的 logo+转圈开屏，原生背景 → 主页内容 无缝衔接。
      home: const MainPage(),
    );
  }

  ThemeData _buildTheme(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final base = ColorScheme.fromSeed(
      seedColor: AppColors.brand,
      brightness: brightness,
    );
    // 深色模式把 surface 系列一并压到纯黑：M3 的对话框 / 底部弹层 / 菜单 /
    // Chip 等默认都从 colorScheme.surface 取底色，不覆盖的话会从纯黑页面上
    // 冒出一堆灰面板，OLED 上很扎眼。
    // 需要层级的用 surfaceContainerHigh 那一档（极暗灰），或靠描边。
    final scheme = isDark
        ? base.copyWith(
            surface: AppColors.darkBg,
            surfaceContainerLowest: AppColors.darkBg,
            surfaceContainerLow: AppColors.darkBg,
            surfaceContainer: AppColors.darkBg,
            surfaceContainerHigh: AppColors.darkSurface,
            surfaceContainerHighest: AppColors.darkSurface,
            outlineVariant: AppColors.darkOutline,
          )
        : base;
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor:
          isDark ? AppColors.darkBg : AppColors.lightBg,
      dividerColor: isDark ? AppColors.darkDivider : AppColors.lightDivider,
      appBarTheme: AppBarTheme(
        backgroundColor: isDark ? AppColors.darkBg : Colors.white,
        foregroundColor: isDark ? Colors.white : const Color(0xFF303133),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        backgroundColor: isDark ? AppColors.darkBg : Colors.white,
        selectedItemColor: isDark ? Colors.white : const Color(0xFF303133),
        unselectedItemColor:
            isDark ? Colors.white70 : const Color(0xFF909399),
        type: BottomNavigationBarType.fixed,
      ),
      cardTheme: CardThemeData(
        color: isDark ? AppColors.darkBg : Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      dividerTheme: DividerThemeData(
        color: isDark ? AppColors.darkDivider : AppColors.lightDivider,
        thickness: 1,
        space: 1,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: isDark ? AppColors.darkSurface : Colors.white,
        surfaceTintColor: Colors.transparent,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: isDark ? AppColors.darkSurface : Colors.white,
        surfaceTintColor: Colors.transparent,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: isDark ? AppColors.darkSurface : Colors.white,
        surfaceTintColor: Colors.transparent,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? AppColors.darkSurface : Colors.white,
      ),
      listTileTheme: ListTileThemeData(
        iconColor: isDark ? AppColors.darkSubText : null,
      ),
      tabBarTheme: TabBarThemeData(
        dividerColor: isDark ? AppColors.darkDivider : const Color(0xFFEDEDED),
      ),
    );
  }
}
