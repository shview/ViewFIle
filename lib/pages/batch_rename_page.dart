import 'package:flutter/material.dart';

import '../api/engine_api.dart';

class BatchRenameResult {
  const BatchRenameResult(this.succeeded, {required this.refresh});

  final int succeeded;
  final bool refresh;
}

class BatchRenamePage extends StatefulWidget {
  const BatchRenamePage({super.key, required this.paths});

  final Iterable<String> paths;

  @override
  State<BatchRenamePage> createState() => _BatchRenamePageState();
}

class _BatchRenamePageState extends State<BatchRenamePage> {
  static const _numberingTokens = '{n} 为编号，{name} 为原名称（含扩展名）';
  static final _tokens = RegExp(r'\{n\}|\{name\}');
  final _api = EngineApi();
  final _find = TextEditingController();
  final _replace = TextEditingController();
  final _pattern = TextEditingController(text: '{n}_{name}');
  final _start = TextEditingController(text: '1');
  final _digits = TextEditingController(text: '3');
  late final _paths = widget.paths.toList()..sort();
  List<Map<String, String>>? _plan;
  List<Map<dynamic, dynamic>> _rows = const [];
  BatchRenameResult? _result;
  bool _number = false;
  bool _busy = false;
  bool _applying = false;
  int _changes = 0;
  int _conflicts = 0;
  String? _error;

  @override
  void dispose() {
    _find.dispose();
    _replace.dispose();
    _pattern.dispose();
    _start.dispose();
    _digits.dispose();
    super.dispose();
  }

  void _invalidatePreview() {
    _plan = null;
    _rows = const [];
    _changes = 0;
    _conflicts = 0;
    _error = null;
  }

  List<Map<String, String>>? _buildPlan() {
    final find = _find.text;
    final replace = _replace.text;
    final pattern = _pattern.text;
    final start = int.tryParse(_start.text);
    final digits = int.tryParse(_digits.text);
    if (_number) {
      if (!pattern.contains('{n}') ||
          start == null ||
          start < 0 ||
          start > 999999999 ||
          digits == null ||
          digits < 1 ||
          digits > 12) {
        setState(() => _error = '填写包含 {n} 的模板、0～999999999 的起始编号和 1～12 的位数');
        return null;
      }
    } else if (find.isEmpty) {
      setState(() => _error = '输入要查找的文字');
      return null;
    }
    return [
      for (final (index, path) in _paths.indexed)
        {
          'path': path,
          'newName': _number
              ? pattern.replaceAllMapped(_tokens, (token) {
                  return token[0] == '{n}'
                      ? (start! + index).toString().padLeft(digits!, '0')
                      : _basename(path);
                })
              : _basename(path).replaceAll(find, replace),
        },
    ];
  }

  String _basename(String path) => path.substring(path.lastIndexOf('/') + 1);

  Future<void> _preview() async {
    final plan = _buildPlan();
    if (plan == null) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _invalidatePreview();
      _busy = true;
    });
    try {
      final response = await _api.previewBatchRename(plan);
      if (!mounted) return;
      setState(() {
        if (response['ok'] == true) {
          _readRows(response);
          _plan = plan;
        } else {
          _error = response['error'] as String? ?? '无法预览重命名';
        }
      });
    } catch (_) {
      if (mounted) setState(() => _error = '无法预览重命名');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply() async {
    final plan = _plan;
    if (_busy || plan == null || _conflicts > 0 || _changes == 0) return;
    setState(() {
      _busy = true;
      _applying = true;
    });
    try {
      final response = await _api.batchRename(plan);
      if (!mounted) return;
      setState(() {
        _readRows(response);
        _plan = null;
        _error = response['error'] as String?;
        _result = BatchRenameResult(
          (response['succeeded'] as int?) ?? 0,
          refresh: response['attempted'] == true,
        );
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _plan = null;
          _error = '无法确认重命名结果，请返回列表后刷新';
          _result = const BatchRenameResult(0, refresh: true);
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _applying = false;
        });
      }
    }
  }

  void _readRows(Map<String, dynamic> response) {
    _rows =
        (response['rows'] as List?)?.cast<Map<dynamic, dynamic>>() ?? const [];
    _changes = _rows.where((row) => row['changed'] == true).length;
    _conflicts = _rows.where((row) => row['error'] != null).length;
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    TextInputType? keyboardType,
    String? helperText,
  }) => TextField(
    controller: controller,
    enabled: !_busy,
    keyboardType: keyboardType,
    decoration: InputDecoration(labelText: label, helperText: helperText),
    onChanged: (_) => setState(_invalidatePreview),
  );

  Widget _controls() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(value: false, label: Text('查找替换')),
          ButtonSegment(value: true, label: Text('顺序编号')),
        ],
        selected: {_number},
        onSelectionChanged: _busy
            ? null
            : (selected) => setState(() {
                _number = selected.single;
                _invalidatePreview();
              }),
      ),
      if (_number) ...[
        _field(_pattern, '名称模板', helperText: _numberingTokens),
        Row(
          children: [
            Expanded(
              child: _field(_start, '起始编号', keyboardType: TextInputType.number),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: _field(
                _digits,
                '最少位数',
                keyboardType: TextInputType.number,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Text('按完整路径排序编号'),
      ] else ...[
        _field(_find, '查找文字'),
        _field(_replace, '替换为'),
      ],
    ],
  );

  Widget _buildHeader() {
    final result = _result;
    final failed = _conflicts > 0 ? ' · 失败或冲突 $_conflicts 项' : '';
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (result == null) _controls(),
          const SizedBox(height: 12),
          Text(
            result == null
                ? (_plan == null
                      ? '已选 ${_paths.length} 项'
                      : '预计重命名 $_changes 项$failed')
                : '已重命名 ${result.succeeded} 项$failed',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_busy)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Semantics(
                label: _applying ? '正在重命名' : '正在检查路径',
                child: const LinearProgressIndicator(),
              ),
            ),
        ],
      ),
    );
  }

  Widget _row(Map<dynamic, dynamic> row) {
    final path = row['path'] as String;
    final target = row['target'] as String?;
    final error = row['error'] as String?;
    final changed = row['changed'] == true;
    final applied = row['applied'] == true;
    return ListTile(
      dense: true,
      title: Text(path),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (changed && target != null)
            Text(applied ? '已改为 $target' : '目标 $target'),
          if (!changed && error == null) const Text('名称未变化'),
          if (_result != null && changed && !applied && error == null)
            const Text('未执行'),
          if (error != null)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_applying && _result == null,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop && !_applying && _result != null) {
        Navigator.pop(context, _result);
      }
    },
    child: Scaffold(
      appBar: AppBar(title: const Text('批量重命名')),
      body: ListView.builder(
        itemCount: _rows.length + 1,
        itemBuilder: (context, index) =>
            index == 0 ? _buildHeader() : _row(_rows[index - 1]),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: _result != null
              ? FilledButton(
                  onPressed: () => Navigator.pop(context, _result),
                  child: const Text('返回列表'),
                )
              : Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _busy ? null : _preview,
                        child: const Text('检查并预览'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton(
                        onPressed:
                            _busy ||
                                _plan == null ||
                                _conflicts > 0 ||
                                _changes == 0
                            ? null
                            : _apply,
                        child: Text(_applying ? '正在重命名…' : '执行重命名'),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    ),
  );
}
