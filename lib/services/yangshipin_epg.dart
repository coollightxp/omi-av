import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/epg_program.dart';

/// 央视频 EPG（内置节目单的数据源）。
///
/// 接口：`GET https://capi.yangshipin.cn/api/yspepg/program/<pid>`
/// 返回 protobuf（application/octet-stream），必须带 Referer。
/// 结构（手工解析确认）：
///   顶层 f1 = 节目总数，f2 = repeated Program，f3 = 状态，f4 = 服务器时间
///   Program: f1 = 节目 id(string)、f2 = 标题(string)、
///            f3 = 开始时间(unix 秒, varint)、f4 = 结束时间(unix 秒, varint)
///
/// pid 就是央视频官网 `yangshipin.cn/tv/home?pid=<pid>` 里的编号，
/// 与内置清单 `ysp-<pid>` / `ysp-sat-<pid>` 的 tvg-id 一一对应，
/// 因此下载后可按 tvg-id 精确匹配，不依赖台名。
class YangshipinEpg {
  static const String _base =
      'https://capi.yangshipin.cn/api/yspepg/program/';

  static const Map<String, String> _headers = {
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0 Safari/537.36',
    'Referer': 'https://yangshipin.cn/tv/home',
    'Accept': 'application/octet-stream',
  };

  /// 并发拉取多个 pid，返回 `pid -> 节目列表`（按开始时间排序）。
  ///
  /// 单个频道失败/超时直接跳过，不影响其它频道；[onProgress] 每完成
  /// 一个 pid 回调一次（已完成数, 总数），供界面显示进度。
  static Future<Map<String, List<EpgProgram>>> fetch(
    List<String> pids, {
    int concurrency = 10,
    Duration timeout = const Duration(seconds: 6),
    void Function(int done, int total)? onProgress,
  }) async {
    final out = <String, List<EpgProgram>>{};
    if (pids.isEmpty) return out;
    final targets = <String>{...pids}.toList();
    final client = http.Client();
    var next = 0;
    var done = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= targets.length) return;
        final pid = targets[i];
        try {
          final list = await _fetchOne(client, pid, timeout);
          if (list.isNotEmpty) out[pid] = list;
        } catch (_) {
          // 这个台没有节目单 / 网络抖动，跳过
        }
        done++;
        onProgress?.call(done, targets.length);
      }
    }

    try {
      final workers =
          targets.length < concurrency ? targets.length : concurrency;
      await Future.wait(List.generate(workers, (_) => worker()));
    } finally {
      client.close();
    }
    return out;
  }

  static Future<List<EpgProgram>> _fetchOne(
    http.Client client,
    String pid,
    Duration timeout,
  ) async {
    final resp = await client
        .get(Uri.parse('$_base$pid'), headers: _headers)
        .timeout(timeout);
    if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return const [];
    return parsePrograms(pid, resp.bodyBytes);
  }

  /// 解析 EPG protobuf。字段缺失时跳过该条，保证不因单条异常丢整份节目单。
  static List<EpgProgram> parsePrograms(String pid, Uint8List data) {
    final result = <EpgProgram>[];
    var i = 0;
    while (i < data.length) {
      final key = _varint(data, i);
      if (key == null) break;
      i = key.next;
      final field = key.value >> 3;
      final wire = key.value & 7;
      if (wire == 0) {
        final v = _varint(data, i);
        if (v == null) break;
        i = v.next;
      } else if (wire == 1) {
        i += 8;
      } else if (wire == 2) {
        final len = _varint(data, i);
        if (len == null) break;
        i = len.next;
        final end = i + len.value;
        if (end > data.length) break;
        if (field == 2) {
          final p = _parseProgram(pid, data.sublist(i, end));
          if (p != null) result.add(p);
        }
        i = end;
      } else if (wire == 5) {
        i += 4;
      } else {
        break;
      }
    }
    result.sort((a, b) => a.startTime.compareTo(b.startTime));
    return result;
  }

  static EpgProgram? _parseProgram(String pid, Uint8List data) {
    String? id;
    String? title;
    int? start;
    int? end;
    var i = 0;
    while (i < data.length) {
      final key = _varint(data, i);
      if (key == null) break;
      i = key.next;
      final field = key.value >> 3;
      final wire = key.value & 7;
      if (wire == 0) {
        final v = _varint(data, i);
        if (v == null) break;
        i = v.next;
        if (field == 3) start = v.value;
        if (field == 4) end = v.value;
      } else if (wire == 2) {
        final len = _varint(data, i);
        if (len == null) break;
        i = len.next;
        final stop = i + len.value;
        if (stop > data.length) break;
        if (field == 1) {
          id = utf8.decode(data.sublist(i, stop), allowMalformed: true);
        }
        if (field == 2) {
          title = utf8.decode(data.sublist(i, stop), allowMalformed: true);
        }
        i = stop;
      } else if (wire == 1) {
        i += 8;
      } else if (wire == 5) {
        i += 4;
      } else {
        break;
      }
    }
    if (title == null || title.trim().isEmpty || start == null) return null;
    final startTime = DateTime.fromMillisecondsSinceEpoch(start * 1000);
    final endTime = end != null
        ? DateTime.fromMillisecondsSinceEpoch(end * 1000)
        : startTime.add(const Duration(minutes: 30));
    return EpgProgram(
      id: id ?? '$pid-$start',
      channelId: pid,
      title: title.trim(),
      startTime: startTime,
      endTime: endTime,
    );
  }

  static ({int value, int next})? _varint(Uint8List b, int i) {
    var value = 0;
    var shift = 0;
    while (true) {
      if (i >= b.length) return null;
      final c = b[i++];
      value |= (c & 0x7f) << shift;
      if ((c & 0x80) == 0) break;
      shift += 7;
      if (shift > 63) return null;
    }
    return (value: value, next: i);
  }
}
