import 'package:flutter/material.dart';

import '../api/engine_api.dart';

/// 目标目录选择器：浏览目录树，选定后返回路径。
/// 用于复制/移动的目标位置。
class DestPickerPage extends StatefulWidget {
  const DestPickerPage({
    super.key,
    required this.title,
    this.initialDir = '/storage/emulated/0',
    this.allowCreate = true,
  });

  final String title;
  final String initialDir;
  final bool allowCreate;

  @override
  State<DestPickerPage> createState() => _DestPickerPageState();
}

class _DestPickerPageState extends State<DestPickerPage> {
  final _api = EngineApi();
  String _currentDir = '/storage/emulated/0';
  List<Map<dynamic, dynamic>> _dirs = [];
  bool _loading = true;
  String? _error;
  String _sortKey = 'name';
  bool _sortDesc = false;

  @override
  void initState() {
    super.initState();
    _currentDir = widget.initialDir;
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final r = await _api.listDir(_currentDir);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (r['ok'] == true) {
        _dirs = List<Map<dynamic, dynamic>>.from(r['entries'] ?? const [])
            .where((e) => e['isDir'] == true)
            .toList();
        _sortDirs();
      } else {
        _dirs = [];
        _error = r['error'] as String?;
      }
    });
  }

  void _sortDirs() {
    int cmp(Map a, Map b) {
      switch (_sortKey) {
        case 'size':
          return ((a['dirSize'] as num?)?.toInt() ?? 0)
              .compareTo((b['dirSize'] as num?)?.toInt() ?? 0);
        case 'time':
          return ((a['mtime'] as num?)?.toInt() ?? 0)
              .compareTo((b['mtime'] as num?)?.toInt() ?? 0);
        default:
          return (a['name'] as String? ?? '')
              .toLowerCase()
              .compareTo((b['name'] as String? ?? '').toLowerCase());
      }
    }

    _dirs.sort((a, b) {
      final c = cmp(a, b);
      return _sortDesc ? -c : c;
    });
  }

  Future<void> _pickSort() async {
    final v = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('排序'),
        children: [
          for (final (k, label) in const [
            ('name', '名称'),
            ('size', '大小'),
            ('time', '修改时间'),
          ])
            ListTile(
              title: Text(label),
              dense: true,
              trailing: _sortKey == k
                  ? const Icon(Icons.check_circle)
                  : const Icon(Icons.radio_button_unchecked),
              onTap: () => Navigator.pop(context, k),
            ),
          ListTile(
            title: Text(_sortDesc ? '当前：降序' : '当前：升序'),
            subtitle: const Text('点击切换'),
            dense: true,
            trailing: const Icon(Icons.swap_vert),
            onTap: () => Navigator.pop(context, 'desc'),
          ),
        ],
      ),
    );
    if (v == null) return;
    setState(() {
      if (v == 'desc') {
        _sortDesc = !_sortDesc;
      } else {
        _sortKey = v;
      }
    });
    _sortDirs();
  }

  /// 没有上一级可回的目录：内部存储根与文件系统根
  bool get _atTop => _currentDir == '/storage/emulated/0' || _currentDir == '/';

  void _navigateUp() {
    if (_atTop) return;
    final cut = _currentDir.lastIndexOf('/');
    _currentDir = cut <= 0 ? '/' : _currentDir.substring(0, cut);
    _load();
  }

  Future<void> _newFolder() async {
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('新建文件夹'),
        content: TextField(controller: ctl, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('创建')),
        ],
      ),
    );
    if (ok != true || !mounted || ctl.text.trim().isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    final name = ctl.text.trim();
    final path = '$_currentDir/$name';
    // listDir 成功 = 已有同名目录
    final r = await _api.listDir(path);
    if (!mounted) return;
    if (r['ok'] == true) {
      messenger.showSnackBar(SnackBar(content: Text('新建失败：“$name”已存在')));
      return;
    }
    // 直接用原生 mkdir
    final created = await _api.mkdir(path);
    if (!mounted) return;
    if (!created) {
      messenger.showSnackBar(
          const SnackBar(content: Text('新建文件夹失败（无权限或名称无效）')));
      return;
    }
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: _atTop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _navigateUp();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: [
            IconButton(
              tooltip: '排序',
              onPressed: _pickSort,
              icon: const Icon(Icons.sort),
            ),
            IconButton(
              tooltip: '上一级',
              onPressed: _atTop ? null : _navigateUp,
              icon: const Icon(Icons.arrow_upward),
            ),
            if (widget.allowCreate)
              IconButton(
                tooltip: '新建文件夹',
                onPressed: _newFolder,
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
          ],
        ),
        body: Column(
          children: [
            // 当前路径
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
              child: Text(
                _currentDir,
                style: theme.textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // 目录列表
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Center(child: Text(_error!, style: theme.textTheme.bodySmall))
                      : _dirs.isEmpty
                          ? Center(
                              child: Text('无子文件夹',
                                  style: theme.textTheme.bodySmall))
                          : ListView.builder(
                              itemCount: _dirs.length,
                              itemExtent: 56,
                              itemBuilder: (context, i) {
                                final d = _dirs[i];
                                final count =
                                    (d['dirCount'] as num?)?.toInt() ?? 0;
                                return ListTile(
                                  dense: true,
                                  leading: Icon(Icons.folder,
                                      color: theme.colorScheme.primary),
                                  title: Text(d['name'] as String? ?? ''),
                                  trailing: Text('$count 项',
                                      style: theme.textTheme.bodySmall),
                                  onTap: () {
                                    _currentDir = d['path'] as String;
                                    _load();
                                  },
                                );
                              },
                            ),
            ),
          ],
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              icon: const Icon(Icons.check),
              label: Text('选择此处'),
              onPressed: () => Navigator.pop(context, _currentDir),
            ),
          ),
        ),
      ),
    );
  }
}
