import 'package:flutter/material.dart';

import '../utils/file_category_store.dart';

/// 打开「文件类别」编辑器：改名称/扩展名、隐藏、新增、删除（内置类不可删）。
/// 返回 null 表示取消；否则返回新的类别列表（调用方负责持久化）。
Future<List<FileCategory>?> showCategoryEditor(
  BuildContext context,
  List<FileCategory> categories,
) =>
    showDialog<List<FileCategory>>(
      context: context,
      builder: (_) => _CategoryEditorDialog(categories: categories),
    );

/// 编辑单个类别（新增时 [existing] 为 null）。返回 null 表示取消。
///
/// 控制器交给 [_EditCategoryDialog] 自己持有：弹窗的退场动画期间文本框还会重建，
/// 在 showDialog 返回后立刻 dispose 会触发「TextEditingController used after disposed」。
Future<FileCategory?> _editOne(
  BuildContext context,
  FileCategory? existing,
  List<FileCategory> all,
) =>
    showDialog<FileCategory>(
      context: context,
      builder: (_) => _EditCategoryDialog(existing: existing, all: all),
    );

class _EditCategoryDialog extends StatefulWidget {
  const _EditCategoryDialog({required this.existing, required this.all});

  final FileCategory? existing;
  final List<FileCategory> all;

  @override
  State<_EditCategoryDialog> createState() => _EditCategoryDialogState();
}

class _EditCategoryDialogState extends State<_EditCategoryDialog> {
  late final TextEditingController _name =
      TextEditingController(text: widget.existing?.name ?? '');
  late final TextEditingController _ext =
      TextEditingController(text: widget.existing?.extensions.join(', ') ?? '');
  late bool _hidden = widget.existing?.hidden ?? false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _ext.dispose();
    super.dispose();
  }

  void _save() {
    final existing = widget.existing;
    final candidate = FileCategory(
      id: existing?.id ?? _nextCustomId(widget.all),
      name: _name.text.trim(),
      extensions: normalizeExtensions(_ext.text.split(',')),
      hidden: _hidden,
      builtin: existing?.builtin ?? false,
    );
    final reason = validateCategory(candidate, all: widget.all, originalId: candidate.id);
    if (reason != null) {
      setState(() => _error = reason);
      return;
    }
    Navigator.of(context).pop(candidate);
  }

  @override
  Widget build(BuildContext context) {
    final existing = widget.existing;
    return AlertDialog(
      title: Text(existing == null ? '新增类别' : '编辑「${existing.name}」'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: '名称'),
            maxLength: 24,
          ),
          TextField(
            controller: _ext,
            decoration: const InputDecoration(
              labelText: '扩展名（逗号分隔，不含点）',
              hintText: 'jpg, jpeg, png',
            ),
            maxLines: 2,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('在搜索页隐藏'),
            value: _hidden,
            onChanged: (value) => setState(() => _hidden = value),
          ),
          if (_error != null)
            Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
    );
  }
}

/// 新类别的 id：`custom-<n>`，不跟内置 id 撞车。
String _nextCustomId(List<FileCategory> all) {
  var index = 1;
  final used = {for (final category in all) category.id};
  while (used.contains('custom-$index')) {
    index++;
  }
  return 'custom-$index';
}

class _CategoryEditorDialog extends StatefulWidget {
  const _CategoryEditorDialog({required this.categories});

  final List<FileCategory> categories;

  @override
  State<_CategoryEditorDialog> createState() => _CategoryEditorDialogState();
}

class _CategoryEditorDialogState extends State<_CategoryEditorDialog> {
  late List<FileCategory> _categories = List.of(widget.categories);

  Future<void> _edit(FileCategory? existing) async {
    final updated = await _editOne(context, existing, _categories);
    if (updated == null || !mounted) return;
    setState(() {
      final index = _categories.indexWhere((item) => item.id == updated.id);
      if (index < 0) {
        _categories = [..._categories, updated];
      } else {
        _categories[index] = updated;
      }
    });
  }

  void _toggleHidden(FileCategory category) {
    setState(() {
      final index = _categories.indexWhere((item) => item.id == category.id);
      _categories[index] = category.copyWith(hidden: !category.hidden);
    });
  }

  void _delete(FileCategory category) {
    if (category.builtin) return;
    setState(() => _categories.removeWhere((item) => item.id == category.id));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('文件类别'),
      content: SizedBox(
        width: 420,
        // 6 个内置类 + 「新增类别」要在一屏里看全，否则用户以为少了类别。
        height: 560,
        child: ListView(
          children: [
            for (final category in _categories)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  category.hidden ? '${category.name}（已隐藏）' : category.name,
                  style: const TextStyle(fontSize: 14),
                ),
                subtitle: Text(
                  category.extensions.take(10).join(', ') +
                      (category.extensions.length > 10 ? ' …' : ''),
                  style: theme.textTheme.bodySmall,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: category.hidden ? '在搜索页显示' : '在搜索页隐藏',
                      icon: Icon(
                        category.hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                        size: 18,
                      ),
                      onPressed: () => _toggleHidden(category),
                    ),
                    IconButton(
                      tooltip: '编辑',
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      onPressed: () => _edit(category),
                    ),
                    if (!category.builtin)
                      IconButton(
                        tooltip: '删除',
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: () => _delete(category),
                      ),
                  ],
                ),
              ),
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.add, size: 18),
              title: const Text('新增类别', style: TextStyle(fontSize: 14)),
              onTap: () => _edit(null),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_categories),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
