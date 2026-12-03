import 'package:flutter/material.dart';

import '../api/engine_api.dart';
import '../utils/format.dart';

/// 按大小和文件头初筛，再用完整内容的 SHA-256 确认重复。
class DupePage extends StatefulWidget {
  const DupePage({super.key});

  @override
  State<DupePage> createState() => _DupePageState();
}

class _DupeGroup {
  _DupeGroup(this.size, {this.sha256});
  final int size;
  final String? sha256;
  bool get verified => sha256 != null;
  final files = <Map<dynamic, dynamic>>[];

  List<String> get paths => files.map((file) => file['path'] as String).toList();
}

class _DupePageState extends State<DupePage> {
  final _api = EngineApi();
  final _sizeCtl = TextEditingController(text: '10');

  String? _phase;
  double? _progress;
  List<_DupeGroup> _groups = [];
  int _scanned = 0;
  int _dupBytes = 0;
  final _selected = <String>{};

  Future<void> _start() async {
    final mb = double.tryParse(_sizeCtl.text.trim());
    if (mb == null || !mb.isFinite || mb <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请输入有效的大小阈值（MB）')));
      return;
    }
    setState(() {
      _phase = 'scan';
      _progress = null;
      _groups = const [];
      _scanned = 0;
      _dupBytes = 0;
      _selected.clear();
    });
    try {
      final start = await _api.searchStart(
        '>=${(mb * 1024 * 1024).ceil()}b',
        sortKey: 'size',
        sortDesc: true,
        hideDot: true,
      );
      final total = (start['total'] as num?)?.toInt() ?? 0;
      final session = (start['id'] as num?)?.toInt() ?? -1;
      final bySize = <int, List<Map<dynamic, dynamic>>>{};
      var fetched = 0;
      while (mounted && fetched < total) {
        final page = await _api.searchPage(session, fetched, 500);
        if (page.isEmpty) throw StateError('索引已更新，请重新扫描');
        for (final item in page) {
          if (item['isDir'] == true) continue;
          final size = (item['size'] as num?)?.toInt() ?? 0;
          bySize.putIfAbsent(size, () => []).add(item);
        }
        fetched += page.length;
        if (mounted) setState(() => _progress = fetched / total);
      }
      if (!mounted) return;
      final candidates = [
        for (final MapEntry(key: size, value: files) in bySize.entries)
          if (files.length >= 2) _DupeGroup(size)..files.addAll(files),
      ]..sort((a, b) => b.size.compareTo(a.size));
      setState(() {
        _scanned = fetched;
        _groups = candidates;
        _phase = 'hash';
        _progress = null;
      });
      await _refine(List<_DupeGroup>.of(candidates));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('查重失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _phase = null);
    }
  }

  Future<String?> _digest(String path) async {
    final result = await _api.hashFile(path, reportProgress: false);
    final sha256 = result['sha256'];
    return result['ok'] == true &&
            sha256 is String &&
            RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256)
        ? sha256.toLowerCase()
        : null;
  }

  Future<void> _refine(List<_DupeGroup> candidates) async {
    var done = 0;
    for (final group in candidates) {
      if (!mounted) return;
      final byHead = <String, List<Map<dynamic, dynamic>>>{};
      for (final file in group.files) {
        if (!mounted) return;
        final result = await _api.hashHead(file['path'] as String);
        final digest = result['md5'];
        if (result['ok'] == true && digest is String && digest.isNotEmpty) {
          byHead.putIfAbsent(digest, () => []).add(file);
        }
      }
      final refined = <_DupeGroup>[];
      for (final candidates in byHead.values.where((group) => group.length > 1)) {
        final byContent = <String, List<Map<dynamic, dynamic>>>{};
        for (final file in candidates) {
          if (!mounted) return;
          final digest = await _digest(file['path'] as String);
          if (digest != null) byContent.putIfAbsent(digest, () => []).add(file);
        }
        for (final MapEntry(key: digest, value: identical) in byContent.entries) {
          if (identical.length >= 2) {
            refined.add(_DupeGroup(group.size, sha256: digest)..files.addAll(identical));
          }
        }
      }
      if (!mounted) return;
      done++;
      setState(() {
        _progress = done / candidates.length;
        final index = _groups.indexOf(group);
        _groups.replaceRange(index, index + 1, refined);
        _dupBytes = _groups.where((group) => group.verified).fold<int>(
            0, (bytes, group) => bytes + group.size * (group.files.length - 1));
      });
    }
  }

  void _selectGroup(_DupeGroup group, Iterable<String> selection) {
    if (!group.verified) return;
    final paths = group.paths;
    final next = selection.toSet();
    if (paths.every(next.contains)) next.remove(paths.first);
    _selected.removeAll(paths);
    _selected.addAll(paths.where(next.contains));
  }

  Future<void> _deleteSelected() async {
    if (_phase != null || _selected.isEmpty) return;
    final selected = Set<String>.of(_selected);
    final count = selected.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除重复文件？'),
        content: Text('核对每组保留的文件后，永久删除仍然匹配的 $count 项。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _phase = 'delete';
      _progress = null;
    });
    try {
      var deleted = 0;
      for (final group in _groups.where((group) => group.verified)) {
        if (!mounted) return;
        final victims = group.paths.where(selected.contains).toList();
        final retained = group.paths.where((path) => !selected.contains(path));
        if (victims.isEmpty || retained.isEmpty) continue;

        final verified = <String>[];
        for (final path in victims) {
          if (!mounted) return;
          if (await _digest(path) == group.sha256) verified.add(path);
        }
        if (verified.isEmpty) continue;
        for (final keeper in retained) {
          if (!mounted) return;
          if (await _digest(keeper) != group.sha256) continue;
          if (!mounted) return;
          final result = await _api.delete(verified);
          deleted += (result['deleted'] as num?)?.toInt() ?? 0;
          break;
        }
      }
      if (!mounted) return;
      final detail = deleted == count
          ? '已删除 $deleted 项'
          : '已删除 $deleted 项，保留 ${count - deleted} 项（文件变化、无法校验或删除失败）';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(detail)));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除中断：$error')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _phase = null;
          _groups.clear();
          _selected.clear();
          _dupBytes = 0;
          _scanned = 0;
        });
      }
    }
  }

  @override
  void dispose() {
    _sizeCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _phase != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('大文件查重'),
        actions: [
          PopupMenuButton<String>(
            tooltip: '批量选择',
            icon: const Icon(Icons.checklist),
            enabled: !busy && _groups.any((group) => group.verified),
            onSelected: (choice) => setState(() {
              if (choice == 'none') {
                _selected.clear();
                return;
              }
              for (final group in _groups.where((group) => group.verified)) {
                switch (choice) {
                  case 'all':
                    _selectGroup(group, group.paths);
                  case 'invert':
                    _selectGroup(group, group.paths.where((path) => !_selected.contains(path)));
                  case 'old':
                    final newest = [...group.files]..sort((a, b) =>
                        ((b['mtime'] as num?)?.toInt() ?? 0).compareTo(
                            (a['mtime'] as num?)?.toInt() ?? 0));
                    _selectGroup(group, newest.skip(1).map((file) => file['path'] as String));
                }
              }
            }),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'all', child: Text('每组留一份并选择其余文件')),
              PopupMenuItem(value: 'none', child: Text('全不选')),
              PopupMenuItem(value: 'invert', child: Text('反选')),
              PopupMenuItem(value: 'old', child: Text('选中所有旧版本（每组保留最新）')),
            ],
          ),
          if (_selected.isNotEmpty)
            IconButton(
              tooltip: '删除所选',
              icon: Icon(Icons.delete, color: theme.colorScheme.error),
              onPressed: busy ? null : _deleteSelected,
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(
              children: [
                const Text('大于'),
                const SizedBox(width: 8),
                SizedBox(
                  width: 64,
                  child: TextField(
                    controller: _sizeCtl,
                    enabled: !busy,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                        isDense: true, suffixText: 'MB'),
                    style: const TextStyle(fontSize: 14),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: busy ? null : _start,
                  child: Text(_groups.isEmpty ? '开始' : '重新扫描'),
                ),
                const Spacer(),
                if (_groups.isNotEmpty)
                  Text(
                    '${_groups.length} 组 · 可释放 ${fmtSize(_dupBytes)}',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.outline),
                  ),
              ],
            ),
          ),
          if (busy)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  LinearProgressIndicator(value: _progress, minHeight: 3),
                  const SizedBox(height: 4),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      switch (_phase) {
                        'scan' => '扫描大文件…',
                        'delete' => '复核并删除已选副本…',
                        _ => '校验文件内容…',
                      },
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _groups.isEmpty && !busy
                ? Center(
                    child: Text(
                        _scanned > 0 ? '未发现重复的大文件' : '输入大小阈值后开始查重',
                        style: theme.textTheme.bodySmall),
                  )
                : ListView.builder(
                    itemCount: _groups.length,
                    itemBuilder: (context, i) => _buildGroup(theme, _groups[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildGroup(ThemeData theme, _DupeGroup g) {
    final groupPaths = g.paths;
    final selCount = groupPaths.where(_selected.contains).length;
    final selectable = _phase == null && g.verified;
    final groupChecked = selCount == groupPaths.length - 1;
    final groupPartial = selCount > 0 && !groupChecked;
    return ExpansionTile(
      dense: true,
      leading: Checkbox(
        tristate: true,
        value: groupChecked
            ? true
            : groupPartial
                ? null
                : false,
        onChanged: !selectable ? null : (_) => setState(() {
          _selectGroup(g, groupChecked ? const <String>[] : groupPaths);
        }),
      ),
      title: Text(
        '${g.files.first['name']} × ${g.files.length} · 每份 ${fmtSize(g.size)}'
        '${g.verified ? '' : ' · 待校验…'}',
        style: TextStyle(
            fontSize: 13,
            color: g.verified ? null : theme.colorScheme.outline),
      ),
      subtitle: Text(
        g.verified
            ? '可释放 ${fmtSize(g.size * (g.files.length - 1))} · 每组留一份'
            : '大小相同的候选，等待完整内容校验',
        style: TextStyle(
            fontSize: 11, color: theme.colorScheme.outline),
      ),
      children: [
        for (final f in g.files)
          ListTile(
            dense: true,
            leading: IconButton(
              icon: Icon(
                _selected.contains(f['path'])
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                color: _selected.contains(f['path'])
                    ? theme.colorScheme.primary
                    : theme.colorScheme.outline,
              ),
              onPressed: !selectable ? null : () => setState(() {
                final path = f['path'] as String;
                if (!_selected.remove(path) && selCount < groupPaths.length - 1) {
                  _selected.add(path);
                }
              }),
            ),
            title: Text(
              f['path'] as String? ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(left: 16, bottom: 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(Icons.done_all, size: 16),
              label: const Text('选中新出的重复（保留最早）', style: TextStyle(fontSize: 12)),
              onPressed: !selectable ? null : () => setState(() {
                final oldest = [...g.files]..sort((a, b) =>
                    ((a['mtime'] as num?)?.toInt() ?? 0).compareTo(
                        (b['mtime'] as num?)?.toInt() ?? 0));
                _selectGroup(g, oldest.skip(1).map((file) => file['path'] as String));
              }),
            ),
          ),
        ),
      ],
    );
  }
}
