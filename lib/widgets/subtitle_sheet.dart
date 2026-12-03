/// 在线字幕搜索面板。
///
/// 交互参考 Muse Player：顶部切来源，中间输入关键词（默认带出当前片名），
/// 下面按语言筛选（仅 OpenSubtitles），结果点一条就下载并立即加载。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../models/subtitle.dart';
import '../services/online_subtitle.dart';
import '../services/subtitle_parser.dart';
import '../utils/app_colors.dart';

/// 面板返回：track 为 null 表示用户主动关掉了字幕
class SubtitlePick {
  final SubtitleTrack? track;

  const SubtitlePick(this.track);
}

/// OpenSubtitles 的语言选项（迅雷那路不支持筛选，靠文件名标注）
const _languages = <String, String>{
  'chi': '简体',
  'zht': '繁体',
  'eng': '英文',
  'jpn': '日文',
  '': '全部',
};

/// 偏移显示：+1.5s / -0.8s / 0.0s
String _formatOffset(int ms) {
  final seconds = ms / 1000;
  final sign = seconds > 0 ? '+' : '';
  return '$sign${seconds.toStringAsFixed(1)}s';
}

Future<SubtitlePick?> showSubtitleSearchSheet({
  required BuildContext context,
  required String title,
  SubtitleSource initialSource = SubtitleSource.xunlei,
  String initialLanguage = 'chi',
  SubtitleTrack? current,
  VoidCallback? onOffsetChanged,
}) {
  return showModalBottomSheet<SubtitlePick>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => SubtitleSearchSheet(
      title: title,
      initialSource: initialSource,
      initialLanguage: initialLanguage,
      current: current,
      onOffsetChanged: onOffsetChanged,
    ),
  );
}

class SubtitleSearchSheet extends StatefulWidget {
  /// 播放器标题，用来猜搜索词
  final String title;
  final SubtitleSource initialSource;
  final String initialLanguage;

  /// 已经加载的字幕（有的话顶部显示出来，可以微调时间轴或关掉）
  final SubtitleTrack? current;

  /// 偏移被改动时回调。播放页据此让画面上的字幕**当场重画**——
  /// 暂停状态下视频控制器不会再发通知，不主动通知就看不到变化。
  final VoidCallback? onOffsetChanged;

  const SubtitleSearchSheet({
    super.key,
    required this.title,
    this.initialSource = SubtitleSource.xunlei,
    this.initialLanguage = 'chi',
    this.current,
    this.onOffsetChanged,
  });

  @override
  State<SubtitleSearchSheet> createState() => _SubtitleSearchSheetState();
}

class _SubtitleSearchSheetState extends State<SubtitleSearchSheet> {
  late final TextEditingController _query;
  late SubtitleSource _source;
  late String _language;
  SubtitleTrack? _track;

  bool _loading = false;
  bool _searched = false;
  String? _error;
  String? _downloadingUrl;
  List<OnlineSubtitle> _results = const [];

  /// 长按连发用的计时器，松手 / 面板关闭都要取消
  Timer? _repeatTimer;

  /// 偏移数字刚变过时短暂高亮，给「按到了」一个明确反馈
  bool _flash = false;
  Timer? _flashTimer;

  @override
  void initState() {
    super.initState();
    _source = widget.initialSource;
    _language = widget.initialLanguage;
    _track = widget.current;
    _query = TextEditingController(
      text: OnlineSubtitleService.suggestQuery(widget.title),
    );
    // 打开就按当前片名搜一次，省掉用户再点一下
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void dispose() {
    _stopRepeat();
    _flashTimer?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final keyword = _query.text.trim();
    if (keyword.isEmpty) {
      setState(() {
        _error = '请输入片名关键词';
        _results = const [];
        _searched = true;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _searched = true;
      _results = const [];
    });
    try {
      final list = await OnlineSubtitleService.search(
        query: keyword,
        languageId: _language,
        source: _source,
      );
      if (!mounted) return;
      setState(() {
        _results = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _friendly(e);
        _loading = false;
      });
    }
  }

  Future<void> _pick(OnlineSubtitle item) async {
    if (_downloadingUrl != null) return;
    setState(() {
      _downloadingUrl = item.downloadUrl;
      _error = null;
    });
    try {
      final text = await OnlineSubtitleService.downloadText(item);
      final track = SubtitleParser.parse(
        text,
        title: item.fileName,
        format: item.format,
      );
      if (track == null) {
        throw Exception('字幕内容解析不出来，换一条试试');
      }
      if (!mounted) return;
      Navigator.of(context).pop(SubtitlePick(track));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _friendly(e);
        _downloadingUrl = null;
      });
    }
  }

  String _friendly(Object e) {
    final text = e.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final subText = isDark ? AppColors.darkSubText : AppColors.lightSubText;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          // 平板 / 桌面全屏播放时，弹窗贴满整屏会很难看
          constraints: const BoxConstraints(maxWidth: 640),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '查找在线字幕',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (_track != null)
                        TextButton(
                          onPressed: () =>
                              Navigator.of(context).pop(const SubtitlePick(null)),
                          child: const Text('关闭字幕'),
                        ),
                    ],
                  ),
                ),

                // 已加载的字幕：就地微调时间轴，外挂字幕和片源差几秒很常见
                if (_track != null) _buildCurrentTrack(subText),

                // 来源
                _sectionLabel('字幕来源', subText),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: SubtitleSource.values
                        .map((s) => _chip(
                              label: s.label,
                              selected: _source == s,
                              onTap: () {
                                if (_source == s) return;
                                setState(() => _source = s);
                                if (_searched) _search();
                              },
                            ))
                        .toList(),
                  ),
                ),

                const SizedBox(height: 12),

                // 关键词
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _query,
                          // 别用 url 类型：国产输入法会切成安全键盘
                          keyboardType: TextInputType.text,
                          textInputAction: TextInputAction.search,
                          onSubmitted: (_) => _search(),
                          decoration: const InputDecoration(
                            labelText: '片名关键词',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed:
                            _loading || _downloadingUrl != null ? null : _search,
                        child: const Text('搜索'),
                      ),
                    ],
                  ),
                ),

                // 语言（仅 OpenSubtitles 支持）
                if (_source == SubtitleSource.openSubtitles) ...[
                  const SizedBox(height: 12),
                  _sectionLabel('字幕语言', subText),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _languages.entries
                          .map((e) => _chip(
                                label: e.value,
                                selected: _language == e.key,
                                onTap: () {
                                  if (_language == e.key) return;
                                  setState(() => _language = e.key);
                                  if (_searched) _search();
                                },
                              ))
                          .toList(),
                    ),
                  ),
                ],

                const SizedBox(height: 12),
                const Divider(height: 1),

                Flexible(child: _buildBody(subText)),

                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
                  child: Text(
                    '字幕来自 ${_source.label}，选中后立即加载，不必重新播放',
                    style: TextStyle(fontSize: 11.5, color: subText),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 已加载的字幕：文件名 + 时间轴微调。
  ///
  /// 外挂字幕的时间轴是按别的片源压的，和当前片子差几秒很常见；
  /// 这里直接改 [SubtitleTrack.offsetMs]，播放页下一帧就跟着变。
  Widget _buildCurrentTrack(Color subText) {
    final track = _track!;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '当前字幕：${track.title}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _stepButton('提前 0.5s', () => _nudge(-500)),
              const SizedBox(width: 8),
              // 点中间的数值直接归零；改动瞬间高亮一下，表示已经写进去了
              InkWell(
                onTap: () => _nudge(-track.offsetMs),
                borderRadius: BorderRadius.circular(6),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  decoration: BoxDecoration(
                    color: _flash
                        ? scheme.primary.withValues(alpha: 0.18)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _formatOffset(track.offsetMs),
                    style: TextStyle(
                      fontSize: 12.5,
                      color: _flash ? scheme.primary : subText,
                      fontWeight: _flash ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _stepButton('延后 0.5s', () => _nudge(500)),
              const Spacer(),
              Text('${track.length} 条',
                  style: TextStyle(fontSize: 11.5, color: subText)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '单击 0.5 秒、按住连续调整；改完立即生效，画面上的字幕会跟着挪，不用再确认',
            style: TextStyle(fontSize: 10.5, color: subText, height: 1.35),
          ),
        ],
      ),
    );
  }

  /// 改偏移并立刻通知播放页重画字幕。
  ///
  /// ±120 秒已经远超实际需要，这里兜一下：长按失控时也别把时间轴拉飞。
  void _nudge(int deltaMs) {
    final track = _track;
    if (track == null || deltaMs == 0) return;
    final next = (track.offsetMs + deltaMs).clamp(-120000, 120000);
    // 已经顶到上限就别再重建了，长按按着不放时这里是空转
    if (next == track.offsetMs) return;
    setState(() {
      track.offsetMs = next;
      _flash = true;
    });
    widget.onOffsetChanged?.call();
    // 长按连发时每次都重置，松手后统一淡回去
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      setState(() => _flash = false);
    });
  }

  /// 长按连发：先等 200ms 再以 90ms 的间隔重复，约 5 秒/秒。
  ///
  /// 不用 `Timer.periodic` 立刻开跑，是因为长按判定本身要 500ms，
  /// 再叠一个短延迟手感更稳，也不会和单击的 0.5s 抢触发。
  void _startRepeat(VoidCallback step) {
    _stopRepeat();
    step();
    _repeatTimer = Timer(const Duration(milliseconds: 200), () {
      _repeatTimer =
          Timer.periodic(const Duration(milliseconds: 90), (_) => step());
    });
  }

  void _stopRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  /// 「提前 / 延后」按钮：单击一步，长按连发，松手即停。
  Widget _stepButton(String label, VoidCallback onStep) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onStep,
      onLongPressStart: (_) => _startRepeat(onStep),
      onLongPressEnd: (_) => _stopRepeat(),
      onLongPressCancel: _stopRepeat,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: scheme.outlineVariant),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(label, style: const TextStyle(fontSize: 12)),
      ),
    );
  }

  Widget _sectionLabel(String text, Color color) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 2, 20, 6),
      child: Text(text, style: TextStyle(fontSize: 12, color: color)),
    );
  }

  Widget _chip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? scheme.primary.withValues(alpha: 0.16)
          : Colors.transparent,
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              color: selected ? scheme.primary : null,
              fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(Color subText) {
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text('正在搜索字幕…', style: TextStyle(fontSize: 13, color: subText)),
          ],
        ),
      );
    }

    if (_downloadingUrl != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text('正在下载字幕…', style: TextStyle(fontSize: 13, color: subText)),
          ],
        ),
      );
    }

    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline,
                size: 16, color: Theme.of(context).colorScheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (_results.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
        child: Text(
          _searched ? '没有找到匹配的字幕，换个片名或来源试试' : '输入片名后点搜索',
          style: TextStyle(fontSize: 12.5, color: subText),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '找到 ${_results.length} 条，点任意一条下载并加载',
              style: TextStyle(fontSize: 12, color: subText),
            ),
          ),
        ),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 268),
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: _results.length,
              separatorBuilder: (_, __) =>
                  const Divider(height: 1, indent: 20, endIndent: 20),
              itemBuilder: (context, index) {
                final item = _results[index];
                final meta = [
                  if (item.languageName.isNotEmpty) item.languageName,
                  item.format.toUpperCase(),
                  if (item.downloads > 0) '下载 ${item.downloads}',
                ].join(' · ');
                return InkWell(
                  onTap: () => _pick(item),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.fileName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13.5),
                        ),
                        if (meta.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            meta,
                            style: TextStyle(fontSize: 11.5, color: subText),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
