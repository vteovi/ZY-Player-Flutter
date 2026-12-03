/// 字幕数据结构。
///
/// 只有「时间区间 + 文本」这一种形态：外挂字幕（SRT / WebVTT / ASS）最终
/// 都归一成它，播放页只按当前进度取一条来渲染，不关心原始格式。
library;

/// 一条字幕。
class SubtitleCue {
  /// 起始时间（毫秒）
  final int startMs;

  /// 结束时间（毫秒），恒大于 [startMs]
  final int endMs;

  /// 显示文本，可能含换行
  final String text;

  const SubtitleCue({
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  @override
  String toString() => '[$startMs-$endMs] $text';
}

/// 一份字幕：若干条按时间升序排列的 [SubtitleCue] + 用户调整的时间轴偏移。
class SubtitleTrack {
  /// 文件名，面板里显示「当前字幕」
  final String title;

  /// 原始格式：srt / ass / vtt
  final String format;

  /// 时间轴条目，按 [SubtitleCue.startMs] 升序
  final List<SubtitleCue> cues;

  SubtitleTrack({
    required this.title,
    required this.format,
    required this.cues,
  });

  /// 时间轴偏移（毫秒）。正数 = 字幕整体**延后**出现，负数 = 提前。
  ///
  /// 外挂字幕的时间轴是按某个片源压的，和当前片子差几秒很常见，
  /// 改这个值就能对齐，不用重新下载。
  int _offsetMs = 0;

  int get offsetMs => _offsetMs;

  set offsetMs(int value) {
    if (value == _offsetMs) return;
    _offsetMs = value;
    // 偏移变了以后原来的「上次命中位置」不再可靠，重新定位一次
    _cursor = 0;
  }

  /// 上次命中的下标。顺序播放时从它附近找，避免每帧都二分。
  int _cursor = 0;

  bool get isEmpty => cues.isEmpty;

  int get length => cues.length;

  /// 取 [videoMs] 这一刻要显示的字幕，没有则返回 null。
  ///
  /// [videoMs] 是**视频自己的时间轴**，偏移在这里扣除：字幕延后 2 秒，
  /// 意味着要等到视频走到「字幕原时间 + 2 秒」才显示，等价于拿
  /// `videoMs - offset` 去原始时间轴上查。
  SubtitleCue? cueAt(int videoMs) {
    if (cues.isEmpty) return null;
    final t = videoMs - _offsetMs;

    // 顺序播放时九成以上都命中这里：先看上次那条还在不在，再看下一条
    if (_cursor >= 0 && _cursor < cues.length) {
      final current = cues[_cursor];
      if (t >= current.startMs && t < current.endMs) return current;
      final next = _cursor + 1;
      if (next < cues.length) {
        final n = cues[next];
        if (t >= n.startMs && t < n.endMs) {
          _cursor = next;
          return n;
        }
      }
    }

    // 拖进度条、切换偏移后走二分
    final index = _indexAt(t);
    if (index < 0) return null;
    _cursor = index;
    return cues[index];
  }

  /// 二分找「最后一条 startMs <= t」的条目，并确认它还没结束。
  int _indexAt(int t) {
    var low = 0;
    var high = cues.length - 1;
    var found = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (cues[mid].startMs <= t) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    if (found < 0) return -1;
    return t < cues[found].endMs ? found : -1;
  }
}
