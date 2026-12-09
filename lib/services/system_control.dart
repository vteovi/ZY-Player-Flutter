import 'dart:io';

import 'package:flutter/services.dart';

/// 设备上能接住视频地址的一个应用（由原生侧查询已安装应用得到）。
class ExternalPlayerInfo {
  final String package;
  final String label;

  const ExternalPlayerInfo({required this.package, required this.label});
}

/// 系统亮度与媒体音量的读写，原生侧（Android）实现。
///
/// - 亮度：改的是当前 Activity 窗口的 `screenBrightness`，**不写系统设置**，
///   退出播放页/应用后自动恢复，这也是各家播放器的通行做法。
/// - 音量：直接调 `AudioManager.STREAM_MUSIC`，与侧边音量键同一通道。
///
/// 所有方法在失败时都静默降级（返回默认值 / 忽略），保证播放页不会因为
/// 原生通道异常而崩掉——比如跑在不支持通道的平台上时。
class SystemControl {
  SystemControl._();

  static const MethodChannel _channel = MethodChannel('com.zy.player/system');

  /// 桌面端的窗口通道（全屏 / 画中画 / 版本号），与 `com.zy.player/window` 对应。
  static const MethodChannel _windowChannel =
      MethodChannel('com.zy.player/window');

  /// 当前亮度，0.0 ~ 1.0。读不到时返回 0.5。
  static Future<double> brightness() async {
    try {
      final value = await _channel.invokeMethod<double>('getBrightness');
      return _clamp(value ?? 0.5);
    } catch (_) {
      return 0.5;
    }
  }

  static Future<void> setBrightness(double value) async {
    try {
      await _channel.invokeMethod<void>(
        'setBrightness',
        <String, dynamic>{'value': _clamp(value)},
      );
    } catch (_) {
      // 忽略：亮度调不了不应该影响播放
    }
  }

  /// 当前媒体音量，0.0 ~ 1.0。读不到时返回 0.5。
  static Future<double> volume() async {
    try {
      final value = await _channel.invokeMethod<double>('getVolume');
      return _clamp(value ?? 0.5);
    } catch (_) {
      return 0.5;
    }
  }

  static Future<void> setVolume(double value) async {
    try {
      await _channel.invokeMethod<void>(
        'setVolume',
        <String, dynamic>{'value': _clamp(value)},
      );
    } catch (_) {
      // 忽略
    }
  }

  /// Android API 等级（`Build.VERSION.SDK_INT`）。仅用于播放页的诊断信息，
  /// 读不到时返回 0。
  static Future<int> androidSdkInt() async {
    try {
      return await _channel.invokeMethod<int>('getSdkInt') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 调起第三方播放器播放 [url]，返回原生侧给的状态码：
  ///
  /// - `ok`：已经弹出选择器 / 直接进入播放器
  /// - `no_url`：地址为空
  /// - `no_app`：设备上没有能处理这个地址的应用
  /// - `no_player`：设置里指定的播放器打不开这个地址（可能被卸载了）
  /// - `error`：调起过程中抛异常
  ///
  /// [customPath] 是用户在设置里指定的播放器可执行文件路径（Windows 专属）。
  /// 非空且文件存在时优先用它启动；为空则走自动查找（Windows）/ 系统选择器（Android）。
  /// [package] 是用户在设置里指定的播放器包名（Android 专属）；非空时直接
  /// 调起它，为空则弹系统选择器。
  ///
  /// 走自写通道而不引 `url_launcher`：后者是「浏览器式」的 ACTION_VIEW，
  /// m3u8 直链在多数机型上只会弹浏览器，用户要的是「选播放器」。
  static Future<String> openWithExternalPlayer({
    required String url,
    String title = '',
    String? customPath,
    String? package,
  }) async {
    if (url.isEmpty) return 'no_url';
    if (Platform.isWindows) {
      return _openExternalWindows(url, customPath: customPath);
    }
    try {
      final status = await _channel.invokeMethod<String>(
        'openWithExternalPlayer',
        <String, dynamic>{
          'url': url,
          'title': title,
          'package': package ?? '',
        },
      );
      return status ?? 'error';
    } catch (_) {
      return 'error';
    }
  }

  /// 列出设备上能接住视频地址的应用，供设置页选择「指定外部播放器」。
  /// 始终包含「系统分享」（package 为空）这一项，由调用方自己加。
  /// 查询不到（非 Android / 通道异常）时返回空列表，不影响其它设置。
  static Future<List<ExternalPlayerInfo>> listExternalPlayers() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw =
          await _channel.invokeListMethod<dynamic>('listExternalPlayers') ??
              const <dynamic>[];
      return raw
          .map(
            (e) {
              final map = Map<dynamic, dynamic>.from(e as Map);
              return ExternalPlayerInfo(
                package: (map['package'] ?? '').toString(),
                label: (map['label'] ?? '').toString(),
              );
            },
          )
          .where((e) => e.package.isNotEmpty && e.label.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Windows 上常见的视频播放器可执行文件名与固定安装路径。
  /// 源地址多是 m3u8，浏览器播不了，所以优先找真正的播放器。
  static const List<String> _winPlayerExes = [
    'PotPlayerMini64.exe',
    'PotPlayerMini.exe',
    'vlc.exe',
    'mpv.exe',
    'mpc-hc64.exe',
    'mpc-hc.exe',
  ];

  static const List<String> _winPlayerFixedPaths = [
    r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
    r'C:\Program Files (x86)\DAUM\PotPlayer\PotPlayerMini64.exe',
    r'C:\Program Files\VideoLAN\VLC\vlc.exe',
    r'C:\Program Files (x86)\VideoLAN\VLC\vlc.exe',
  ];

  /// Windows：①用户指定的播放器路径优先（文件存在时）；②注册表 App Paths / 固定路径
  /// 找已装播放器，直接带 URL 启动；③找不到就 explorer 交给系统默认关联
  /// （没有关联时系统自己弹「打开方式」）。
  ///
  /// [customPath] 非空且文件存在时，直接启动它并带上 [url]；启动失败直接返回
  /// `error`（用户明确选了某个播放器，不应再静默回退到别的）。
  /// 若指定的文件不存在，则忽略该设置、继续走自动查找。
  static Future<String> _openExternalWindows(
    String url, {
    String? customPath,
  }) async {
    if (customPath != null && customPath.trim().isNotEmpty) {
      final path = customPath.trim();
      if (File(path).existsSync()) {
        try {
          await Process.start(path, [url], mode: ProcessStartMode.detached);
          return 'ok';
        } catch (_) {
          return 'error';
        }
      }
      // 指定了但文件不存在：忽略该设置，继续走下面的自动查找
    }
    for (final exe in _winPlayerExes) {
      final path = await _resolveAppPath(exe);
      if (path == null) continue;
      try {
        await Process.start(path, [url], mode: ProcessStartMode.detached);
        return 'ok';
      } catch (_) {
        // 注册表里的路径可能已失效，继续试下一个
      }
    }
    for (final path in _winPlayerFixedPaths) {
      if (!File(path).existsSync()) continue;
      try {
        await Process.start(path, [url], mode: ProcessStartMode.detached);
        return 'ok';
      } catch (_) {
        // 文件可能存在但启动失败，继续
      }
    }
    try {
      await Process.start('explorer.exe', [url],
          mode: ProcessStartMode.detached);
      return 'ok';
    } catch (_) {
      return 'error';
    }
  }

  /// 在注册表 App Paths（HKLM + HKCU）里查 [exe] 的真实安装路径。
  static Future<String?> _resolveAppPath(String exe) async {
    const roots = [
      r'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
      r'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths',
      r'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
    ];
    for (final root in roots) {
      try {
        final result = await Process.run(
          'reg',
          ['query', '$root\\$exe', '/ve'],
          // reg.exe 输出用的是系统 OEM 代码页（中文系统 = GBK），用 systemEncoding 解
          stdoutEncoding: systemEncoding,
        ).timeout(const Duration(seconds: 3));
        if (result.exitCode != 0) continue;
        final match =
            RegExp(r'REG_SZ\s+(.+\.exe)', caseSensitive: false)
                .firstMatch(result.stdout.toString());
        if (match == null) continue;
        // App Paths 的默认值可能带引号存储（如 "C:\My Program\PotPlayer\...exe"）
        final path =
            match.group(1)!.trim().replaceAll('"', '').trim();
        if (path.isEmpty || !File(path).existsSync()) continue;
        return path;
      } catch (_) {
        // reg 不可用 / 超时：忽略，继续查下一个根
      }
    }
    return null;
  }

  /// 播放时保持屏幕常亮。开启会给当前窗口加 FLAG_KEEP_SCREEN_ON，
  /// 关闭（暂停 / 退出播放页）则清掉。失败静默降级。
  static Future<void> setKeepScreenOn(bool on) async {
    try {
      await _channel.invokeMethod<void>(
        'setKeepScreenOn',
        <String, dynamic>{'value': on},
      );
    } catch (_) {
      // 忽略
    }
  }

  /// 强制使用软件解码器播放（仅 Android 生效）。
  ///
  /// 设置后写到原生静态开关 `PlaybackConfig.forceSoftwareDecode`，ExoPlayer
  /// 下次构建时按它选择「软件优先」的 MediaCodecSelector。用于兼容部分机型
  /// 硬解 H.264 High Profile/1080p 抛 MediaCodecVideoRenderer error 的情况。
  /// 失败静默降级——通道异常不应影响播放。
  static Future<void> setForceSoftwareDecode(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>(
        'setForceSoftwareDecode',
        <String, dynamic>{'value': on},
      );
    } catch (_) {
      // 忽略
    }
  }

  /// 当前安装包的版本名（如 `1.17.0`）。读不到返回空串。
  ///
  /// 走原生 `PackageManager` 而不是 `package_info_plus`：
  /// 版本更新的比较基准是**已安装包**的 versionCode，只能从系统取，
  /// 写死在 Dart 里会随版本号同步遗漏而出错。
  ///
  /// Windows 没有包管理器，版本号由 runner 在编译期注入（`FLUTTER_VERSION`），
  /// 经 `com.zy.player/window` 的 `getAppVersion` 返回，格式 `1.62.5+280`。
  static Future<String> appVersionName() async {
    if (Platform.isWindows) {
      final full = await _desktopVersion();
      if (full.isEmpty) return '';
      return full.split('+').first;
    }
    if (!Platform.isAndroid) return '';
    try {
      return await _channel.invokeMethod<String>('getAppVersionName') ?? '';
    } catch (_) {
      return '';
    }
  }

  /// 当前安装包的 versionCode。读不到返回 0。
  static Future<int> appVersionCode() async {
    if (Platform.isWindows) {
      final full = await _desktopVersion();
      final parts = full.split('+');
      if (parts.length < 2) return 0;
      return int.tryParse(parts[1]) ?? 0;
    }
    if (!Platform.isAndroid) return 0;
    try {
      return await _channel.invokeMethod<int>('getAppVersionCode') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 桌面端完整版本号（`1.62.5+280`），读不到返回空串。
  static Future<String> _desktopVersion() async {
    try {
      return await _windowChannel.invokeMethod<String>('getAppVersion') ?? '';
    } catch (_) {
      return '';
    }
  }

  /// 本进程 CPU 占用率（**整机百分比**，已按核心数折算）。读不到返回 -1。
  ///
  /// 只在 Windows 上实现：Dart 没有读 CPU 的 API，`ProcessInfo` 只有内存。
  /// 原生侧用 `GetProcessTimes` 取内核+用户时间，与上一次调用求差，再除以
  /// 两次调用的墙钟时间和核心数。**这是个差值接口**：第一次调用必然返回 -1，
  /// 必须间隔一段时间再调（见 `PerfMonitor`，每秒一次）。
  ///
  /// 用途只有一个：判断「卡顿时 CPU 跳高」是不是本进程造成的。是本进程 →
  /// 继续查 Dart / GPU；不是 → 说明被系统或别的程序抢占，改代码没用。
  static Future<double> processCpuPercent() async {
    if (!Platform.isWindows) return -1;
    try {
      final value =
          await _windowChannel.invokeMethod<double>('getProcessCpu');
      return value ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// 是否已允许「安装未知来源应用」（Android 8.0+ 需要，低版本恒为 true）。
  static Future<bool> canInstallPackages() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('canInstallPackages') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 跳到系统的「安装未知来源应用」授权页。
  static Future<void> openInstallPermissionSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openInstallPermissionSettings');
    } catch (_) {
      // 忽略：部分定制 ROM 没有这个页面
    }
  }

  /// 调系统安装器安装本地 APK，返回原生侧状态码：
  ///
  /// - `ok`：已拉起系统安装界面
  /// - `no_file`：文件不存在（下载没落盘）
  /// - `no_permission`：没有「安装未知来源应用」权限，需要先去授权
  /// - `error`：调起失败（常见原因是签名与已安装版本不一致）
  ///
  /// 用 `FileProvider` 生成 `content://` 而不是 `file://`：
  /// Android 7.0+ 直接用 `file://` 会抛 `FileUriExposedException`。
  static Future<String> installApk(String path) async {
    if (!Platform.isAndroid) return 'error';
    if (path.isEmpty) return 'no_file';
    try {
      final status = await _channel.invokeMethod<String>(
        'installApk',
        <String, dynamic>{'path': path},
      );
      return status ?? 'error';
    } catch (_) {
      return 'error';
    }
  }

  /// 用系统浏览器打开链接（更新下载失败时的兜底：让用户自己去下载）。
  static Future<bool> openUrl(String url) async {
    if (url.isEmpty) return false;
    if (Platform.isWindows) {
      try {
        await Process.start('explorer.exe', [url],
            mode: ProcessStartMode.detached);
        return true;
      } catch (_) {
        return false;
      }
    }
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openUrl',
        <String, dynamic>{'url': url},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static double _clamp(double value) {
    if (value.isNaN) return 0;
    if (value < 0) return 0;
    if (value > 1) return 1;
    return value;
  }
}
