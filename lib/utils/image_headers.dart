import 'dart:collection';

/// 海报图片的请求头：**浏览器 UA + 源站 Referer**。
///
/// 采集站的图床普遍开着防盗链：
///  - 有的校验 `Referer`，缺了直接 403（返回一张防盗链占位图或干脆连不上）；
///  - 有的按 UA 分发，`Dart/3.x (dart:io)` 这类 UA 一律拒（实测部分图床直接
///    掐连接，`cached_network_image` 拿到的就是一个失败的请求）。
///
/// Flutter 的图片组件默认**什么头都不带**，所以同一个源在别的播放器里海报正常、
/// 在这里却一片空白（或破图标）。这里给每张海报配上「从哪个源站来的」信息，
/// 请求时带上前述两个头。
///
/// ⚠️ Referer 取的是**源站域名**而不是图床域名：防盗链校验的就是「你从哪个页面
/// 点进来的」，图床自己的域名反而不在白名单里。
class ImageHeaders {
  ImageHeaders._();

  /// 与接口请求同一口径的浏览器 UA（见 `HttpService._browserUserAgent`）。
  ///
  /// 刻意不用桌面 UA：手机端已装 App 的场景下，部分站点对「桌面 UA 却要图片」
  /// 的组合另眼相看；安卓 UA 与真实环境一致，最不容易被拦。
  static const String userAgent =
      'Mozilla/5.0 (Linux; Android 12; Mobile) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 最多记多少条「海报 → 源站」映射。
  ///
  /// 只是一个加速用的旁路表，超了按插入顺序丢最老的；丢了顶多退回「按图床自己
  /// 的域名当 Referer」，不会影响图片能不能出来。
  static const int _maxEntries = 800;

  static final LinkedHashMap<String, String> _referer =
      LinkedHashMap<String, String>();

  /// 记下这张海报属于哪个源站（由取数层在解析片单时调用）。
  ///
  /// 同一张图可能被多个源复用，后到的覆盖先到的问题不大：两者的 Referer 都是
  /// 「采集站域名」，防盗链只看是不是个像样的来源页。
  static void remember(String pic, String api) {
    if (pic.isEmpty || api.isEmpty) return;
    final origin = _originOf(api);
    if (origin.isEmpty) return;
    final old = _referer.remove(pic);
    _referer[pic] = origin;
    if (old == null && _referer.length > _maxEntries) {
      // 丢最早插入的那条（LinkedHashMap 保序）
      _referer.remove(_referer.keys.first);
    }
  }

  /// 批量登记一页片单的封面。
  static void rememberAll(Iterable<String> pics, String api) {
    for (final pic in pics) {
      remember(pic, api);
    }
  }

  /// 取这张海报该带的请求头；拿不到任何信息时返回 null（交给组件用默认值）。
  static Map<String, String>? of(String pic) {
    if (pic.isEmpty) return const <String, String>{'User-Agent': userAgent};
    // 本地文件（缓存命中走 Image.file）不需要头，这里只管网络请求
    final referer = _referer[pic] ?? _originOf(pic);
    return <String, String>{
      'User-Agent': userAgent,
      if (referer.isNotEmpty) 'Referer': '$referer/',
    };
  }

  /// `https://a.b.com/x/api.php` -> `https://a.b.com`
  static String _originOf(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return '';
    final scheme = uri.scheme.isEmpty ? 'https' : uri.scheme;
    return '$scheme://${uri.host}';
  }
}
