import 'dart:convert';

/// 一个「文件类别」：名称 + 扩展名集合，搜索页的类别筛选按它过滤。
///
/// 内置 6 类（图片/视频/音频/文档/APK/压缩包）不可删除（可以改名、改扩展名、隐藏），
/// 用户新增的类别可以删除。类别 id 存进偏好后不能随意改，否则历史配置会指向不存在的类别。
class FileCategory {
  const FileCategory({
    required this.id,
    required this.name,
    required this.extensions,
    this.hidden = false,
    this.builtin = false,
  });

  final String id;
  final String name;
  final Set<String> extensions;
  final bool hidden;
  final bool builtin;

  FileCategory copyWith({
    String? name,
    Set<String>? extensions,
    bool? hidden,
  }) =>
      FileCategory(
        id: id,
        name: name ?? this.name,
        extensions: extensions ?? this.extensions,
        hidden: hidden ?? this.hidden,
        builtin: builtin,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'ext': extensions.toList()..sort(),
        'hidden': hidden,
      };

  static FileCategory? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! String || id.isEmpty || name is! String || name.trim().isEmpty) {
      return null;
    }
    final ext = raw['ext'];
    // 扩展名既接受数组，也接受逗号分隔的字符串（手改过偏好时更宽容）。
    final extensions = switch (ext) {
      final List<dynamic> list => normalizeExtensions(list.map((e) => '$e')),
      final String text => normalizeExtensions(text.split(',')),
      _ => <String>{},
    };
    if (extensions.isEmpty) return null;
    return FileCategory(
      id: id,
      name: name.trim(),
      extensions: extensions,
      hidden: raw['hidden'] == true,
      builtin: builtinIds.contains(id),
    );
  }
}

/// 内置类别的 id：这六个不可删除。搜索页的「全部」不是类别。
const builtinIds = {'image', 'video', 'audio', 'doc', 'apk', 'archive'};

/// 扩展名归一化：去空格、去前导点、转小写、丢空项、去重。
Set<String> normalizeExtensions(Iterable<String> raw) => {
      for (final item in raw)
        if (item.trim().replaceAll(RegExp(r'^\s*\.+'), '').toLowerCase() case final ext
            when ext.isNotEmpty)
          ext,
    };

/// 内置 6 类的默认定义（扩展名与引擎里 `FileCategories` 的同源）。
List<FileCategory> defaultCategories() => const [
      FileCategory(
        id: 'image',
        name: '图片',
        extensions: {
          'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp', 'dng', 'avif',
        },
        builtin: true,
      ),
      FileCategory(
        id: 'video',
        name: '视频',
        extensions: {
          'mp4', 'mkv', 'avi', 'mov', 'webm', '3gp', 'm4v', 'flv', 'ts', 'mpeg', 'mpg',
        },
        builtin: true,
      ),
      FileCategory(
        id: 'audio',
        name: '音频',
        extensions: {
          'mp3', 'flac', 'wav', 'ogg', 'm4a', 'aac', 'opus', 'amr', 'wma', 'mid',
        },
        builtin: true,
      ),
      FileCategory(
        id: 'doc',
        name: '文档',
        extensions: {
          'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'md',
          'epub', 'mobi', 'csv', 'json', 'xml', 'html', 'htm',
        },
        builtin: true,
      ),
      FileCategory(
        id: 'apk',
        name: 'APK',
        extensions: {'apk', 'xapk', 'apks'},
        builtin: true,
      ),
      FileCategory(
        id: 'archive',
        name: '压缩包',
        extensions: {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'},
        builtin: true,
      ),
    ];

/// 解析偏好里存的 JSON：缺什么补什么，坏数据不污染默认值。
///
/// - 空/非法 JSON → 默认 6 类；
/// - 缺某个内置类 → 用默认定义补上（用户可能手改过存储）；
/// - 用户自定义类里 id 与内置类撞车的，丢掉（不让自定义覆盖内置）。
List<FileCategory> parseCategories(String? raw) {
  final defaults = defaultCategories();
  if (raw == null || raw.trim().isEmpty) return defaults;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return defaults;
  }
  if (decoded is! List) return defaults;
  final parsed = <String, FileCategory>{};
  for (final item in decoded) {
    final category = FileCategory.fromJson(item);
    if (category == null) continue;
    if (category.builtin && parsed.containsKey(category.id)) continue;
    parsed[category.id] = category;
  }
  // 内置类一个都不许少：缺的用默认值补。
  for (final fallback in defaults) {
    parsed.putIfAbsent(fallback.id, () => fallback);
  }
  // 顺序按默认顺序排内置类，自定义类跟在后面。
  return [
    for (final fallback in defaults) parsed[fallback.id]!,
    for (final entry in parsed.entries)
      if (!builtinIds.contains(entry.key)) entry.value,
  ];
}

/// 编码成偏好里的字符串。
String encodeCategories(List<FileCategory> categories) =>
    jsonEncode([for (final category in categories) category.toJson()]);

/// 校验一个类别是否可以保存；返回 null 表示通过，否则是给界面看的中文原因。
String? validateCategory(
  FileCategory candidate, {
  required List<FileCategory> all,
  required String originalId,
}) {
  final name = candidate.name.trim();
  if (name.isEmpty) return '名称不能为空';
  if (name.length > 24) return '名称最多 24 个字符';
  if (candidate.extensions.isEmpty) return '至少填一个扩展名';
  if (candidate.extensions.length > 64) return '扩展名最多 64 个';
  for (final other in all) {
    if (other.id == originalId) continue;
    if (other.name.trim() == name) return '已经有同名类别：$name';
  }
  // 自定义类与内置类扩展名完全撞车会让人困惑，但不禁止；只在「完全一样」时提醒。
  for (final other in all) {
    if (other.id == originalId || other.extensions.length != candidate.extensions.length) {
      continue;
    }
    if (other.extensions.containsAll(candidate.extensions)) {
      return '扩展名与「${other.name}」完全相同';
    }
  }
  return null;
}

/// 给搜索页用：可见类别按顺序排好，前面补一个「全部」（id 为空）。
List<(String?, String)> categoryChips(List<FileCategory> categories) => [
      (null, '全部'),
      for (final category in categories)
        if (!category.hidden) (category.id, category.name),
    ];

/// 某个类别对应的扩展名集合（找不到就是空集合，表示不过滤成未知类别）。
Set<String> categoryExtensions(List<FileCategory> categories, String? id) {
  if (id == null) return const {};
  for (final category in categories) {
    if (category.id == id) return category.extensions;
  }
  return const {};
}
