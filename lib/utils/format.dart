import 'package:flutter/material.dart';

String fmtSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String fmtDate(int msSinceEpoch) {
  if (msSinceEpoch <= 0) return '—';
  final d = DateTime.fromMillisecondsSinceEpoch(msSinceEpoch);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

/// 复制 / 移动 / 删除失败时的提示文案。
/// 引擎拒绝执行时（如扫描中：{ok:false, error:"扫描请求优先，请稍后再试"}）只有
/// error、没有计数：直接显示原因；否则用计数按 [partial] 拼接。
/// 无论哪种情况都不会输出 “null”。[doneKey] 是成功计数的键。
String opFailureText(
  Map<dynamic, dynamic> r,
  String action,
  String Function(int done, int failed) partial, {
  String doneKey = 'succeeded',
}) {
  final done = r[doneKey];
  final failed = r['failedCount'];
  final error = r['error'];
  if (error is String && error.isNotEmpty && (done == null || failed == null)) {
    return '$action失败：$error';
  }
  int count(Object? value) => value is num ? value.toInt() : 0;
  return partial(count(done), count(failed));
}

/// 按扩展名给出人类可读类型 + 图标 + 颜色。
/// [folderColor]：文件夹图标颜色（默认跟随主题主色）
(String, IconData, Color?) describe(String name, bool isDir,
    {Color? folderColor}) {
  if (isDir) return ('文件夹', Icons.folder, folderColor ?? const Color(0xFF64B5F6));
  final dot = name.lastIndexOf('.');
  final ext = dot >= 0 && dot < name.length - 1
      ? name.substring(dot + 1).toLowerCase()
      : '';
  if (const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'heic', 'heif', 'avif'}.contains(ext)) {
    return ('图片', Icons.image, Colors.deepPurpleAccent);
  }
  if (const {'mp4', 'mkv', 'avi', 'mov', 'webm', '3gp', 'flv', 'ts', 'm4v'}.contains(ext)) {
    return ('视频', Icons.movie, Colors.orangeAccent);
  }
  if (const {'mp3', 'flac', 'wav', 'ogg', 'm4a', 'aac', 'opus', 'amr'}.contains(ext)) {
    return ('音频', Icons.audiotrack, Colors.greenAccent);
  }
  if (const {'apk', 'xapk', 'apks'}.contains(ext)) {
    return ('安装包', Icons.android, Colors.tealAccent);
  }
  if (const {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'lz4', 'zst'}.contains(ext)) {
    return ('压缩包', Icons.folder_zip, Colors.brown);
  }
  if (const {'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'pdf', 'csv'}.contains(ext)) {
    return ('文档', Icons.description, Colors.blueAccent);
  }
  if (const {'txt', 'log', 'md', 'json', 'xml', 'html', 'htm', 'yaml', 'yml', 'ini', 'conf', 'sh'}.contains(ext)) {
    return ('文本', Icons.article, Colors.lightBlueAccent);
  }
  if (const {'iso', 'img'}.contains(ext)) {
    return ('镜像', Icons.album, Colors.blueGrey);
  }
  return ('文件', Icons.insert_drive_file, null);
}
