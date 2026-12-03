/// 外挂字幕解析：SRT / WebVTT / ASS(SSA) → [SubtitleTrack]。
///
/// 只做「时间轴 + 纯文本」，ASS 的字体、颜色、定位等样式一律丢弃 ——
/// 播放页是自己在画面上叠加文字，样式统一由 App 决定，这样不同源的字幕
/// 看起来一致，也不会出现字幕文件里指定的花体字在手机上糊成一团。
library;

import '../models/subtitle.dart';

class SubtitleParser {
  /// 解析字幕文本。[format] 为空时按内容自动判断。
  ///
  /// 返回 null 表示不是可识别的字幕（空内容、格式不对、没有一条有效时间轴）。
  static SubtitleTrack? parse(
    String raw, {
    String title = '',
    String format = '',
  }) {
    final text = _stripBom(raw).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (text.trim().isEmpty) return null;

    final kind = _detect(text, format);
    final List<SubtitleCue> cues;
    switch (kind) {
      case 'ass':
        cues = _parseAss(text);
        break;
      case 'vtt':
        cues = _parseSrtLike(text, webvtt: true);
        break;
      default:
        cues = _parseSrtLike(text, webvtt: false);
    }
    if (cues.isEmpty) return null;
    return SubtitleTrack(title: title, format: kind, cues: cues);
  }

  /// 从文件名取格式，取不到再看内容特征。
  static String _detect(String text, String formatHint) {
    final hint = formatHint.toLowerCase().trim();
    if (hint == 'ass' || hint == 'ssa') return 'ass';
    if (hint == 'vtt' || hint == 'webvtt') return 'vtt';
    if (hint == 'srt') return 'srt';

    if (text.contains('[Script Info]') || text.contains('Dialogue:')) {
      return 'ass';
    }
    if (text.startsWith('WEBVTT')) return 'vtt';
    return 'srt';
  }

  static String _stripBom(String s) {
    if (s.startsWith('\uFEFF')) return s.substring(1);
    // 有些字幕把 BOM 解成了这三个可见字符
    if (s.startsWith('ï»¿')) return s.substring(3);
    return s;
  }

  /// SRT 与 WebVTT 结构接近，共用一套扫描：找到时间行，往下收集到空行。
  static List<SubtitleCue> _parseSrtLike(String text, {required bool webvtt}) {
    final lines = text.split('\n');
    final out = <SubtitleCue>[];
    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final arrow = line.indexOf('-->');
      if (arrow < 0) {
        i++;
        continue;
      }
      final startRaw = line.substring(0, arrow).trim();
      // 右侧可能还带着 WebVTT 的排版提示（align:start position:0%），只取时间
      final rightRaw = line.substring(arrow + 3).trim().split(RegExp(r'\s+')).first;
      final start = _parseTimestamp(startRaw);
      final end = _parseTimestamp(rightRaw);
      i++;

      // 收集正文，直到空行或下一条时间轴
      final buffer = <String>[];
      while (i < lines.length) {
        final body = lines[i];
        if (body.trim().isEmpty) {
          i++;
          break;
        }
        if (body.contains('-->')) break;
        buffer.add(body);
        i++;
      }

      if (start == null || end == null || end <= start) continue;
      final content = _cleanText(buffer.join('\n'), ass: false);
      if (content.isEmpty) continue;
      out.add(SubtitleCue(startMs: start, endMs: end, text: content));
    }
    return _normalize(out);
  }

  /// ASS / SSA：在 [Events] 段里按 `Format:` 声明的字段顺序取 Start / End / Text。
  static List<SubtitleCue> _parseAss(String text) {
    final lines = text.split('\n');
    final out = <SubtitleCue>[];
    var inEvents = false;
    // 默认字段顺序，遇到 Format: 行会被覆盖
    var fields = <String>[
      'layer', 'start', 'end', 'style', 'name',
      'marginl', 'marginr', 'marginv', 'effect', 'text',
    ];

    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('[') && line.endsWith(']')) {
        inEvents = line.toLowerCase() == '[events]';
        continue;
      }
      if (!inEvents) continue;

      if (line.toLowerCase().startsWith('format:')) {
        final list = line.substring(7).split(',');
        if (list.length >= 3) {
          fields = list.map((e) => e.trim().toLowerCase()).toList();
        }
        continue;
      }
      if (!line.toLowerCase().startsWith('dialogue:')) continue;

      final body = line.substring(9).trim();
      final parts = body.split(',');
      if (parts.length < fields.length) continue;

      final startIdx = fields.indexOf('start');
      final endIdx = fields.indexOf('end');
      final textIdx = fields.indexOf('text');
      if (startIdx < 0 || endIdx < 0 || textIdx < 0) continue;
      if (textIdx >= parts.length) continue;

      final start = _parseTimestamp(parts[startIdx]);
      final end = _parseTimestamp(parts[endIdx]);
      // Text 是最后一个字段，本身可能带逗号，不能当分隔符拆散
      final content = _cleanText(parts.sublist(textIdx).join(','), ass: true);

      if (start == null || end == null || end <= start) continue;
      if (content.isEmpty) continue;
      out.add(SubtitleCue(startMs: start, endMs: end, text: content));
    }
    return _normalize(out);
  }

  /// 解析时间戳，返回毫秒。支持：
  /// - `00:01:02,500`（SRT）
  /// - `00:01:02.500` / `01:02.500`（WebVTT）
  /// - `0:01:02.50`（ASS，两位 = 百分秒）
  static int? _parseTimestamp(String raw) {
    var s = raw.trim().replaceAll(',', '.');
    // 去掉 ASS 里可能带的负号、前后空格
    final negative = s.startsWith('-');
    if (negative) s = s.substring(1);
    final m = RegExp(r'^(\d+):(\d{1,2})(?::(\d{1,2}))?(?:\.(\d{1,3}))?$').firstMatch(s);
    if (m == null) return null;

    final a = int.parse(m.group(1)!);
    final b = int.parse(m.group(2)!);
    final c = m.group(3) == null ? null : int.parse(m.group(3)!);

    var ms = c == null ? (a * 60 + b) * 1000 : (a * 3600 + b * 60 + c) * 1000;

    final frac = m.group(4);
    if (frac != null && frac.isNotEmpty) {
      // 1 位 = 0.1 秒，2 位 = 0.01 秒，3 位 = 毫秒
      ms += switch (frac.length) {
        1 => int.parse(frac) * 100,
        2 => int.parse(frac) * 10,
        _ => int.parse(frac),
      };
    }
    return negative ? -ms : ms;
  }

  /// 清掉样式标记，只留可显示的文字。
  static String _cleanText(String input, {required bool ass}) {
    var t = input;
    if (ass) {
      t = t.replaceAll(RegExp(r'\{[^}]*\}'), ''); // {\pos(..)\c&H..&} 之类
      t = t.replaceAll(RegExp(r'\\[Nn]'), '\n');
      t = t.replaceAll(r'\h', ' ');
    } else {
      t = t.replaceAll(RegExp(r'<[^>]*>'), ''); // <i> <font color=..> <c.xx>
      t = t.replaceAll(RegExp(r'\{[^}]*\}'), ''); // 少数 SRT 也混了 ASS 标签
      t = t
          .replaceAll('&nbsp;', ' ')
          .replaceAll('&amp;', '&')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&quot;', '"');
    }
    return t
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('\n')
        .trim();
  }

  /// 按开始时间排序，丢掉起点完全相同的重复条目。
  static List<SubtitleCue> _normalize(List<SubtitleCue> input) {
    final sorted = [...input]..sort((a, b) => a.startMs.compareTo(b.startMs));
    final out = <SubtitleCue>[];
    for (final cue in sorted) {
      if (out.isNotEmpty &&
          out.last.startMs == cue.startMs &&
          out.last.endMs == cue.endMs) {
        continue;
      }
      out.add(cue);
    }
    return out;
  }
}
