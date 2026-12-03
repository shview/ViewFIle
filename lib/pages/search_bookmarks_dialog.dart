import 'package:flutter/material.dart';

import '../utils/search_bookmarks.dart';

class SearchBookmarksDialog extends StatefulWidget {
  const SearchBookmarksDialog({super.key, this.bookmarkCurrent});

  final SearchBookmark Function(String name)? bookmarkCurrent;

  @override
  State<SearchBookmarksDialog> createState() => _SearchBookmarksDialogState();
}

class _SearchBookmarksDialogState extends State<SearchBookmarksDialog> {
  final _name = TextEditingController();
  List<SearchBookmark> _bookmarks = const [];
  bool _busy = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final bookmarks = await SearchBookmarks.load();
      if (mounted) setState(() => _bookmarks = bookmarks);
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取搜索书签');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _write(List<SearchBookmark> updated) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await SearchBookmarks.save(updated);
      if (mounted) setState(() => _bookmarks = updated);
    } catch (_) {
      if (mounted) setState(() => _error = '无法更新搜索书签');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveCurrent() async {
    final makeBookmark = widget.bookmarkCurrent;
    final name = _name.text.trim();
    if (_busy || makeBookmark == null) return;
    if (name.isEmpty || _bookmarks.any((entry) => entry.name == name)) {
      setState(() => _error = name.isEmpty ? '输入书签名称' : '已有同名书签');
      return;
    }
    await _write([..._bookmarks, makeBookmark(name)]);
    if (mounted && _error == null) _name.clear();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('搜索书签'),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.bookmarkCurrent != null) ...[
              TextField(
                controller: _name,
                enabled: !_busy,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _saveCurrent(),
                decoration: const InputDecoration(labelText: '书签名称'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _busy ? null : _saveCurrent,
                icon: const Icon(Icons.bookmark_add_outlined),
                label: const Text('保存当前搜索'),
              ),
            ] else
              const Text('可保存全盘、目录和应用搜索。当前界面范围随列表变化。'),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (_bookmarks.isEmpty && !_busy)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text('暂无搜索书签'),
              ),
            for (final entry in _bookmarks)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(entry.name),
                subtitle: Text(
                  [
                    if (entry.query.isNotEmpty) entry.query,
                    (entry.appScope?['label'] as String?) ??
                        entry.directory ??
                        '全盘',
                  ].join('\n'),
                ),
                onTap: _busy ? null : () => Navigator.pop(context, entry),
                trailing: IconButton(
                  tooltip: '删除 ${entry.name}',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: _busy
                      ? null
                      : () => _write(
                          _bookmarks.where((item) => item != entry).toList(),
                        ),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
