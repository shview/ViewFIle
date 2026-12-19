/// 把 `/diagnostics` 回传的原始 map 渲染成给人看的几行。
///
/// 全部是纯函数：拿不到字段就写「未知」，不猜、不补零——诊断页的意义就是别编。
library;

/// 计数：超过一万就按「万」显示一位小数，否则原样带千分位。
String formatCount(Object? value) {
  final n = _int(value);
  if (n == null) return '未知';
  if (n.abs() >= 10000) {
    final wan = n / 10000.0;
    return '${wan.abs() >= 100 ? wan.toStringAsFixed(0) : wan.toStringAsFixed(1)} 万';
  }
  return '$n';
}

/// 监听目录这类「必须精确」的计数不做「万」缩写，否则 32768 会显示成 3.3 万。
String formatPlainCount(Object? value) {
  final n = _int(value);
  if (n == null) return '未知';
  return '$n';
}
/// 毫秒：小于一秒给毫秒，否则给秒（一位小数）。
String formatMillis(Object? value) {
  final n = _int(value);
  if (n == null) return '未知';
  if (n < 1000) return '$n 毫秒';
  return '${(n / 1000.0).toStringAsFixed(1)} 秒';
}

/// 索引/监听/同步/设备四类状态行；顺序固定，方便界面对齐。
List<String> diagnosticsLines(Map<String, Object?> data) {
  final watcher = data['watcher'];
  final watch = watcher is Map ? watcher : const {};

  final stale = _int(data['staleMs']) ?? 0;
  final fold = data['lastFoldMs'];
  final load = data['loadMs'];
  final lane = data['lastSyncLane'];
  final complete = data['lastSyncComplete'];
  final pending = _int(data['pendingExact']);

  final index = StringBuffer('索引：活 ${formatCount(data['live'])}')
    ..write(' / base ${formatCount(data['base'])}')
    ..write(' / 尾部 ${formatCount(data['tail'])}')
    ..write(' / 墓碑 ${formatCount(data['tombstones'])}');

  final generation = StringBuffer('代际：revision ${formatCount(data['indexRevision'])}')
    ..write(' · generation ${formatCount(data['generation'])}')
    ..write(stale > 0 ? ' · 已置脏 ${formatMillis(stale)}' : ' · 未置脏');

  final foldLine = '折叠：上次 ${formatMillis(fold)}'
      '（载入 ${formatMillis(load)}）';

  final sync = StringBuffer('同步：共 ${formatCount(data['syncTotal'])} 次')
    ..write('，上次 ${formatMillis(data['lastSyncMs'])}')
    ..write(lane is String && lane.isNotEmpty ? '（$lane' : '（')
    ..write(complete == false ? '，未完成）' : '，完成）')
    ..write(_int(data['syncRunning']) == 1 ? ' · 正在同步' : '');

  final mode = watch['mode'];
  final watchLine = StringBuffer('监听：${switch (mode) {
    'fanotify' => 'fanotify 单挂载点',
    'inotify' => 'inotify 逐目录',
    'shizuku' => 'inotify（Shizuku）',
    'fallback' => '回退（只有媒体观察与轮询）',
    'none' => '未在监听',
    _ => '未知',
  }}')
    ..write('（${formatPlainCount(watch['watchedDirs'])}/${formatPlainCount(watch['installedDirs'])} 目录）');
  if (watch['fanUnavailable'] == true) watchLine.write(' · fanotify 不可用');
  if (watch['fallbackPoll'] == true) watchLine.write(' · 轮询中');
  if (pending != null && pending > 0) watchLine.write(' · 待办 $pending 个目录');

  final desktop = data['desktop'];
  final tier = data['tier'];
  final root = data['root'];
  final scan = data['lastScanMs'];
  final device = StringBuffer('设备：层级 ${tier is String && tier.isNotEmpty ? tier : '未知'}')
    ..write(' · root ${root == true ? '已授权' : root == false ? '未授权' : '未知'}')
    ..write(' · 桌面端 ${desktop == true ? '已连接' : desktop == false ? '未连接' : '未知'}');
  if (scan != null) device.write(' · 上次扫描 ${formatMillis(scan)}');

  return [
    index.toString(),
    generation.toString(),
    foldLine,
    sync.toString(),
    watchLine.toString(),
    device.toString(),
  ];
}

int? _int(Object? value) => switch (value) {
      final int v => v,
      final num v => v.toInt(),
      final String v => int.tryParse(v.trim()),
      _ => null,
    };

/// 结论枚举 → 中文；认不出的值一律「未知」。
String verdictLabel(String? verdict) => switch (verdict) {
      'indexed' => '在索引里',
      'parent_indexed' => '父目录在索引里',
      'parent_not_indexed' => '父目录也不在索引',
      'excluded' => '被索引范围排除',
      'too_deep' => '超出深度索引',
      'missing' => '路径不存在',
      'no_permission' => '当前层级读不到',
      _ => '未知',
    };

/// 路径诊断结果渲染成几行：结论、事实、提示。字段缺失就写「未知」，不补。
List<String> diagnosisLines(Map<String, Object?> data) {
  final verdict = data['verdict'];
  final path = data['path'];
  final hint = data['hint'];
  String yesNo(Object? v) => v == null ? '未知' : (v == true ? '是' : '否');
  final lines = <String>[
    '结论：${verdictLabel(verdict is String ? verdict : null)}（${path is String && path.isNotEmpty ? path : '未知路径'}）',
    '存在 ${yesNo(data['exists'])} · 可读 ${yesNo(data['readable'])} · '
        '类型 ${data['isDir'] == null ? '未知' : (data['isDir'] == true ? '目录' : '文件')}',
    '在索引 ${yesNo(data['inIndex'])} · '
        '父目录 ${data['parentInIndex'] == null ? '未知' : (data['parentInIndex'] == true ? '在索引' : '不在索引')} · '
        '范围规则 ${data['withinScope'] == null ? '未知' : (data['withinScope'] == true ? '通过' : '排除')}',
  ];
  if (data['depthKnown'] == false) lines.add('深度：未判定（这一版只按目录/文件与范围规则判断）');
  if (hint is String && hint.isNotEmpty) lines.add('提示：$hint');
  return lines;
}