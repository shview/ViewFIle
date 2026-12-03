import 'dart:async';

import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'csv_export_dialog.dart';
import 'design.dart';

class SnapshotWorkspace extends StatefulWidget {
  const SnapshotWorkspace({
    super.key,
    required this.history,
    required this.live,
    required this.activePath,
    required this.loading,
    required this.onOpen,
    required this.onSave,
    required this.onImport,
    required this.onLive,
    required this.openSnapshot,
  });

  final List<DesktopSnapshotSummary> history;
  final DesktopSnapshot? live;
  final String? activePath;
  final bool loading;
  final Future<void> Function(String path) onOpen;
  final Future<void> Function()? onSave;
  final Future<void> Function() onImport;
  final VoidCallback? onLive;
  final Future<DesktopSnapshot> Function(String path) openSnapshot;

  @override
  State<SnapshotWorkspace> createState() => _SnapshotWorkspaceState();
}

class _SnapshotWorkspaceState extends State<SnapshotWorkspace> {
  WorkspaceColors get p => WorkspaceColors.of(context);
  static const _liveChoice = '@live';
  String? _before;
  String? _after;
  var _filter = 'all';
  var _comparing = false;
  var _exporting = false;
  DesktopSnapshotSummary? _baseline;
  DesktopSnapshotSummary? _target;
  List<DesktopChange> _changes = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _chooseDefaults();
  }

  @override
  void didUpdateWidget(covariant SnapshotWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    _chooseDefaults();
  }

  void _chooseDefaults() {
    final saved = widget.history.map((item) => item.path).toSet();
    if (!saved.contains(_before)) _before = widget.history.firstOrNull?.path;
    if (!saved.contains(_after) &&
        (_after != _liveChoice || widget.live == null)) {
      _after = widget.live != null
          ? _liveChoice
          : widget.history
                .where((item) => item.path != _before)
                .firstOrNull
                ?.path;
    }
  }

  Future<void> _compare() async {
    final before = _before;
    final after = _after;
    if (before == null || after == null || before == after || _comparing) {
      return;
    }
    setState(() {
      _comparing = true;
      _error = null;
    });
    try {
      final a = await widget.openSnapshot(before);
      final b = after == _liveChoice
          ? widget.live
          : await widget.openSnapshot(after);
      if (b == null) throw StateError('实时数据当前不可用。');
      final result = await DesktopSnapshot.compare(a, b);
      if (!mounted) return;
      setState(() {
        _baseline = a.summary;
        _target = b.summary;
        _changes = result;
        _filter = 'all';
      });
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _comparing = false);
    }
  }

  Future<void> _exportDiff() async {
    if (_baseline == null || _target == null || _exporting || _comparing) {
      return;
    }
    final changes = _changes;
    setState(() => _exporting = true);
    try {
      final destination = await chooseCsvDestination(
        'ViewFile-differences.csv',
      );
      if (destination == null || !mounted) return;
      final written = await showCsvExportProgress(
        context,
        title: '导出快照差异',
        write: (progress, cancelled) => exportSnapshotDiffCsv(
          changes,
          destination,
          onProgress: progress,
          isCancelled: () => !mounted || cancelled(),
        ),
      );
      if (written != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已导出 ${countLabel(written)} 项差异。')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法导出差异。$error')));
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _filter == 'all'
        ? _changes
        : _changes.where((row) => row.kind == _filter).toList();
    return LayoutBuilder(
      builder: (context, limits) {
        final history = _history();
        final differences = _comparison(rows);
        if (limits.maxWidth < 730) {
          return Column(
            children: [
              Expanded(flex: 4, child: history),
              SizedBox(height: 11),
              Expanded(flex: 5, child: differences),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(width: 277, child: history),
            SizedBox(width: 12),
            Expanded(child: differences),
          ],
        );
      },
    );
  }

  Widget _history() {
    return _panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.all(11),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '本机快照',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: '导入快照',
                  onPressed: widget.loading
                      ? null
                      : () => unawaited(widget.onImport()),
                  icon: Icon(Icons.file_open_outlined, size: 18, color: p.teal),
                ),
                FilledButton.tonalIcon(
                  onPressed: widget.onSave == null || widget.loading
                      ? null
                      : () => unawaited(widget.onSave!()),
                  icon: Icon(Icons.add, size: 16),
                  label: Text('保存'),
                ),
              ],
            ),
          ),
          if (widget.onLive != null)
            ListTile(
              dense: true,
              visualDensity: VisualDensity.compact,
              selected: widget.activePath == null,
              selectedTileColor: p.selection,
              leading: Icon(Icons.sensors, size: 20),
              title: Text(
                widget.live?.summary.name ?? '设备索引',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: widget.onLive,
            ),
          Divider(height: 1),
          Expanded(
            child: widget.history.isEmpty
                ? BlankState(
                    icon: Icons.inventory_2_outlined,
                    title: '暂无已保存快照',
                    detail: '同步完成后保存，用于离线浏览和比较。',
                  )
                : ListView.builder(
                    itemCount: widget.history.length,
                    itemExtent: 64,
                    itemBuilder: (context, i) {
                      final item = widget.history[i];
                      final selected = item.path == widget.activePath;
                      return ListTile(
                        key: ValueKey(item.path),
                        dense: true,
                        selected: selected,
                        selectedTileColor: p.selection,
                        contentPadding: EdgeInsets.symmetric(horizontal: 11),
                        title: Text(
                          item.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '${timeLabel(item.created)}  ${bytesLabel(item.bytes)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: metricStyle.copyWith(
                            color: p.secondary,
                            fontSize: 11,
                          ),
                        ),
                        leading: Icon(Icons.history, size: 18),
                        onTap: widget.loading
                            ? null
                            : () => unawaited(widget.onOpen(item.path)),
                        trailing: selected
                            ? Icon(Icons.check_rounded, size: 17, color: p.teal)
                            : null,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _comparison(List<DesktopChange> rows) {
    final canCompare =
        _before != null && _after != null && _before != _after && !_comparing;
    return _panel(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Text(
              '对比变化',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: _choice(
                    '基准快照',
                    _before,
                    false,
                    (v) => setState(() => _before = v),
                  ),
                ),
                SizedBox(width: 7),
                Icon(Icons.arrow_forward, size: 15, color: p.secondary),
                SizedBox(width: 7),
                Expanded(
                  child: _choice(
                    '目标数据',
                    _after,
                    true,
                    (v) => setState(() => _after = v),
                  ),
                ),
                SizedBox(width: 8),
                FilledButton(
                  onPressed: canCompare ? _compare : null,
                  child: Text('比较'),
                ),
              ],
            ),
          ),
          SizedBox(height: 8),
          if (_comparing) LinearProgressIndicator(minHeight: 2),
          if (_baseline != null && _target != null) ...[
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${_baseline!.name} → ${_target!.name}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.secondary, fontSize: 12),
                    ),
                  ),
                  Text(
                    '${countLabel(rows.length)} 项',
                    style: metricStyle.copyWith(fontSize: 12),
                  ),
                  SizedBox(width: 6),
                  IconButton(
                    tooltip: _exporting ? '正在导出差异' : '导出全部差异为 CSV',
                    onPressed: _exporting || _comparing ? null : _exportDiff,
                    icon: _exporting
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.download_outlined, size: 18),
                  ),
                ],
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              child: Wrap(
                spacing: 7,
                children: [
                  for (final (key, label) in [
                    ('all', '全部'),
                    ('added', '新增'),
                    ('removed', '删除'),
                    ('changed', '修改'),
                  ])
                    ChoiceChip(
                      label: Text(label),
                      selected: _filter == key,
                      onSelected: (_) => setState(() => _filter = key),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            ),
          ],
          if (_error != null)
            Padding(
              padding: EdgeInsets.all(12),
              child: Text(_error!, style: TextStyle(color: p.danger)),
            ),
          Expanded(
            child: rows.isEmpty
                ? BlankState(
                    icon: Icons.compare_arrows_outlined,
                    title: _target == null ? '选择两份数据开始比较' : '当前筛选无变化',
                    detail: _target == null ? '目标可使用已保存快照或当前实时索引。' : null,
                  )
                : ListView.builder(
                    itemExtent: 38,
                    itemCount: rows.length,
                    itemBuilder: (context, i) => _changeRow(rows[i], i),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _choice(
    String label,
    String? value,
    bool allowLive,
    ValueChanged<String?> onChanged,
  ) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        contentPadding: EdgeInsets.fromLTRB(9, 3, 7, 3),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          isExpanded: true,
          isDense: true,
          value: value,
          onChanged: _comparing ? null : onChanged,
          hint: Text('请选择', style: TextStyle(fontSize: 12)),
          style: TextStyle(color: p.ink, fontSize: 12),
          items: [
            if (allowLive && widget.live != null)
              DropdownMenuItem(
                value: _liveChoice,
                child: Text(
                  widget.live!.summary.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            for (final item in widget.history)
              DropdownMenuItem(
                value: item.path,
                child: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _changeRow(DesktopChange change, int i) {
    final (label, color) = switch (change.kind) {
      'added' => ('新增', p.teal),
      'removed' => ('删除', p.danger),
      _ => ('修改', p.warning),
    };
    String sizeOf(DesktopEntry? item) =>
        item == null || item.isDirectory ? '—' : bytesLabel(item.size);
    return ColoredBox(
      color: i.isOdd ? p.stripe : p.surface,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: Text(
                label,
                style: TextStyle(
                  color: color,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Expanded(
              child: Tooltip(
                message: change.path,
                child: Text(
                  change.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ),
            SizedBox(width: 6),
            SizedBox(
              width: 75,
              child: Text(
                sizeOf(change.before),
                textAlign: TextAlign.right,
                style: metricStyle.copyWith(color: p.secondary, fontSize: 11),
              ),
            ),
            SizedBox(width: 4),
            Icon(Icons.arrow_right, size: 14, color: p.secondary),
            SizedBox(
              width: 72,
              child: Text(
                sizeOf(change.after),
                textAlign: TextAlign.right,
                style: metricStyle.copyWith(color: p.ink, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panel(Widget child) => Card.outlined(child: child);
}
