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

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    // Windows 桌面播放：fvp（内置 FFmpeg，支持 HLS/m3u8）实现 video_player
    // 平台接口；仅注册 Windows，Android 仍走 fork 的 ExoPlayer 实现。
    //
    // ⚠️ 纹理尺寸必须封顶。fvp 默认按**视频原始分辨率**建 D3D11 共享纹理：
    // 采集站动辄 4K / 高码率，等于每出一帧就把一整张 3840×2160 交给 Flutter
    // 合成一次，再缩到几百像素的窗口里显示 —— GPU 带宽全花在「搬大图」上，
    // 表现就是一跳一跳地卡（安卓那侧是 ExoPlayer 直接喂 Surface，没这一步，
    // 所以同一个源手机上顺）。
    // 封顶到屏幕物理像素不影响画质：显示区域本来就没有更多像素。
    final screen = WidgetsBinding.instance.platformDispatcher.implicitView?.physicalSize;
    final capWide = screen != null && screen.width >= 320;
    final capHigh = screen != null && screen.height >= 320;
    fvp.registerWith(options: {
      'platforms': ['windows'],
      if (capWide) 'maxWidth': screen.width.round(),
      if (capHigh) 'maxHeight': screen.height.round(),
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
