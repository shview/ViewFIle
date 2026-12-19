import 'format.dart';

/// 「应用数据画像」的纯格式化逻辑：只把引擎回传的 map 变成中文文本，
/// 不碰网络/文件系统，方便单测钉住「未知」「需要 root」这些措辞。

/// 大小：缺失或非法一律「未知」，不补零也不猜。
String appSizeLabel(Object? value) {
  final bytes = value is int ? value : (value is num ? value.toInt() : null);
  if (bytes == null || bytes < 0) return '未知';
  return fmtSize(bytes);
}

/// 条目数：同上。
String appCountLabel(Object? value) {
  if (value is int && value >= 0) return '$value 项';
  return '未知';
}

/// 把引擎回传的列表项安全地当成 map 列表。
List<Map<Object?, Object?>> appMapList(Object? value) {
  if (value is! List) return const [];
  return value.whereType<Map>().map((e) => Map<Object?, Object?>.from(e)).toList();
}

/// 三类根里的一条：没开 root 时私有根显示「需要 root」而不是 0。
String appRootLine(Map<Object?, Object?> root, {required bool rootAvailable}) {
  final kind = root['kind'] as String? ?? '';
  final label = root['label'] as String? ?? kind;
  if (kind == 'PRIVATE' && !rootAvailable) {
    return '$label：未知（需要 root）';
  }
  return '$label：${appSizeLabel(root['size'])}（${appCountLabel(root['count'])}）';
}

/// 私有根下的一类子目录。
String appSubdirLine(Map<Object?, Object?> subdir) {
  final name = subdir['name'] as String? ?? '-';
  final indexed = subdir['indexed'] == true;
  if (!indexed) return '$name：未索引';
  return '$name：${appSizeLabel(subdir['size'])}（${appCountLabel(subdir['count'])}）';
}

/// 最大的文件：大小 + 完整路径（路径是给「跳到所在目录」用的）。
String appLargestLine(Map<Object?, Object?> file) {
  final size = appSizeLabel(file['size']);
  final path = file['path'] as String? ?? '';
  return '$size  $path';
}

/// 列表里的一行副标题：合计大小 + 各根大小（按根的顺序）。
String appProfileSummary(Map<Object?, Object?> entry, {required bool rootAvailable}) {
  final roots = appMapList(entry['roots']);
  final known = <String>[];
  for (final root in roots) {
    final kind = root['kind'] as String? ?? '';
    if (kind == 'PRIVATE' && !rootAvailable) {
      known.add('root 未授权');
      continue;
    }
    known.add(appSizeLabel(root['size']));
  }
  final head = '合计 ${appSizeLabel(entry['totalSize'])}';
  return known.isEmpty ? head : '$head · ${known.join(' / ')}';
}
