import 'package:flutter/material.dart';

import '../api/engine_api.dart';
import '../utils/app_data_lines.dart';

/// 应用数据画像：按包名回答「这个应用占了多少、占在哪儿、最大的文件是哪些」。
/// 数据全部来自手机端内存索引 + 一次只读 SQL；这里不做任何清理/删除操作。
///
/// 点击某个文件会带着「它所在的目录」返回上一页（`Navigator.pop<String>`），
/// 由调用方（主页抽屉）用现有的跳转能力打开该目录。
class AppDataPage extends StatefulWidget {
  const AppDataPage({super.key, required this.rootAvailable});

  /// 是否已授权 root；没授权时私有根（/data/data）显示「需要 root」而不是 0。
  final bool rootAvailable;

  @override
  State<AppDataPage> createState() => _AppDataPageState();
}

class _AppDataPageState extends State<AppDataPage> {
  final _api = EngineApi();
  List<Map<Object?, Object?>> _packages = const [];
  bool _loading = true;
  String? _error;
  bool _bySize = true;
  bool _rootEffective = false;
  final _expanded = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final payload = await _api.appDataProfiles();
      if (!mounted) return;
      setState(() {
        _packages = appMapList(payload['packages']);
        _rootEffective = payload['rootAvailable'] == true;
        _error = payload['error'] as String?;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  List<Map<Object?, Object?>> get _ordered {
    final list = _packages.toList();
    if (_bySize) {
      list.sort((a, b) {
        final sa = a['totalSize'];
        final sb = b['totalSize'];
        final va = sa is int ? sa : -1;
        final vb = sb is int ? sb : -1;
        if (va != vb) return vb.compareTo(va);
        return (a['pkg'] as String? ?? '').compareTo(b['pkg'] as String? ?? '');
      });
    } else {
      list.sort((a, b) =>
          (a['pkg'] as String? ?? '').compareTo(b['pkg'] as String? ?? ''));
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final packages = _ordered;
    return Scaffold(
      appBar: AppBar(
        title: const Text('应用数据'),
        actions: [
          PopupMenuButton<bool>(
            tooltip: '排序方式',
            icon: const Icon(Icons.tune),
            onSelected: (v) => setState(() => _bySize = v),
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: true,
                checked: _bySize,
                child: const Text('按占用大小排序'),
              ),
              CheckedPopupMenuItem(
                value: false,
                checked: !_bySize,
                child: const Text('按包名排序'),
              ),
            ],
          ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: Column(
        children: [
          if (!(_rootEffective || widget.rootAvailable))
            Card(
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              color: theme.colorScheme.errorContainer,
              child: const Padding(
                padding: EdgeInsets.all(12),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '未检测到 root：应用私有目录（/data/data）无法读取，'
                        '这一栏显示「需要 root」；Android/data 与 obb 仍然可用',
                        style: TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : packages.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            '索引里没有可用的应用目录。\n'
                            '打开 root 并让 /data/data 或 Android/data 进入索引后再回来看。',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                      )
                    : ListView.builder(
                        itemCount: packages.length,
                        itemBuilder: (context, i) => _packageTile(packages[i]),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _packageTile(Map<Object?, Object?> entry) {
    final theme = Theme.of(context);
    final pkg = entry['pkg'] as String? ?? '';
    final roots = appMapList(entry['roots']);
    final subdirs = appMapList(entry['subdirs']);
    final largest = appMapList(entry['largest']);
    final rootAvailable = _rootEffective || widget.rootAvailable;
    return ExpansionTile(
      key: PageStorageKey('app-data-$pkg'),
      initiallyExpanded: _expanded.contains(pkg),
      onExpansionChanged: (open) {
        if (open) {
          _expanded.add(pkg);
        } else {
          _expanded.remove(pkg);
        }
      },
      leading: Icon(
        rootAvailable ? Icons.android : Icons.folder_shared_outlined,
        color: theme.colorScheme.primary,
      ),
      title: Text(pkg, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(appProfileSummary(entry, rootAvailable: rootAvailable)),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      children: [
        for (final root in roots)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                appRootLine(root, rootAvailable: rootAvailable),
                style: theme.textTheme.bodySmall,
              ),
            ),
          ),
        if (subdirs.isNotEmpty) ...[
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Text('私有目录拆分', style: theme.textTheme.labelLarge),
          ),
          for (final subdir in subdirs)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(appSubdirLine(subdir), style: theme.textTheme.bodySmall),
              ),
            ),
        ],
        if (largest.isNotEmpty) ...[
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Text('最大的文件', style: theme.textTheme.labelLarge),
          ),
          for (final file in largest)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(
                appLargestLine(file),
                style: theme.textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () {
                final path = file['path'] as String? ?? '';
                final dir = path.contains('/')
                    ? path.substring(0, path.lastIndexOf('/'))
                    : path;
                Navigator.pop<String>(context, dir);
              },
            ),
        ] else
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('最大的文件：索引里还没有（可能需要重建索引）',
                  style: theme.textTheme.bodySmall),
            ),
          ),
      ],
    );
  }
}
