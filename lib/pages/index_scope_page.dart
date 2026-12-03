import 'package:flutter/material.dart';

import '../api/engine_api.dart';
import '../utils/index_scope_options.dart';
import 'dest_picker_page.dart';

class IndexScopePage extends StatefulWidget {
  const IndexScopePage({super.key, required this.initial});

  final IndexScopeOptions initial;

  @override
  State<IndexScopePage> createState() => _IndexScopePageState();
}

class _IndexScopePageState extends State<IndexScopePage> {
  static const _sharedRoot = '/storage/emulated/0';
  final _api = EngineApi();
  late final _roots = widget.initial.sharedRoots.toSet();
  late final _excluded = widget.initial.excludedDirectories.toSet();
  late final _extensions = widget.initial.excludedExtensions.toSet();
  bool _saving = false;

  Future<String?> _ask(String title, String hint) async {
    var value = '';
    return showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: TextField(
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onChanged: (text) => value = text,
          onSubmitted: (text) => Navigator.pop(dialog, text.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, value.trim()),
            child: const Text('添加'),
          ),
        ],
      ),
    );
  }

  Future<void> _pickRoot() async {
    final path = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            const DestPickerPage(title: '选择共享存储目录', allowCreate: false),
      ),
    );
    if (!mounted || path == null) return;
    setState(() {
      if (path == _sharedRoot) {
        _roots.clear();
      } else {
        _roots.add(path);
      }
    });
  }

  Future<void> _addExcluded() async {
    final path = await _ask('添加排除目录', '/storage/emulated/0/Download/cache');
    if (!mounted || path == null || path.isEmpty) return;
    setState(() => _excluded.add(path));
  }

  Future<void> _addExtensions() async {
    final text = await _ask('添加排除扩展名', 'tmp, log, bak');
    if (!mounted || text == null || text.isEmpty) return;
    final values = text
        .toLowerCase()
        .split(RegExp(r'[\s,，;；]+'))
        .where((part) => part.isNotEmpty)
        .map((part) => part.replaceFirst(RegExp(r'^\*?\.'), ''));
    setState(() => _extensions.addAll(values.where((part) => part.isNotEmpty)));
  }

  Future<void> _save() async {
    final scope = IndexScopeOptions(
      sharedRoots: _roots.toList(),
      excludedDirectories: _excluded.toList(),
      excludedExtensions: _extensions.toList(),
    );
    setState(() => _saving = true);
    try {
      await _api.validateIndexScope(scope);
      await scope.save();
      if (mounted) Navigator.pop(context, scope);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('无法保存索引范围\n$error')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  List<Widget> _section({
    required String title,
    required String detail,
    required Set<String> values,
    required VoidCallback onAdd,
  }) => [
    ListTile(
      title: Text(title),
      subtitle: Text(detail),
      trailing: IconButton(
        tooltip: '添加$title',
        onPressed: _saving ? null : onAdd,
        icon: const Icon(Icons.add),
      ),
    ),
    for (final value in values)
      ListTile(
        dense: true,
        leading: const SizedBox(width: 12),
        title: Text(value),
        trailing: IconButton(
          tooltip: '移除 $value',
          onPressed: _saving
              ? null
              : () => setState(() => values.remove(value)),
          icon: const Icon(Icons.close, size: 18),
        ),
      ),
  ];

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('索引目录与排除规则')),
    body: ListView(
      children: [
        ..._section(
          title: '共享存储目录',
          detail: _roots.isEmpty
              ? '当前索引整个共享存储。添加目录后，只扫描选中的共享目录。'
              : '只扫描下列共享目录。选整个共享存储可恢复默认范围。',
          values: _roots,
          onAdd: _pickRoot,
        ),
        const Divider(),
        ..._section(
          title: '排除目录',
          detail: '输入目录的完整路径。该目录及其子目录会从索引中排除。',
          values: _excluded,
          onAdd: _addExcluded,
        ),
        const Divider(),
        ..._section(
          title: '排除扩展名',
          detail: '按文件名后缀过滤。可用逗号分隔多个扩展名。',
          values: _extensions,
          onAdd: _addExtensions,
        ),
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text('特权目录和系统分区由设置中的独立开关控制。排除规则对已启用的范围生效。保存后返回主页，按提示重建索引。'),
        ),
      ],
    ),
    bottomNavigationBar: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(_saving ? '保存中…' : '保存索引范围'),
        ),
      ),
    ),
  );
}
