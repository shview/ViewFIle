import 'dart:async';

import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'csv_export_dialog.dart';
import 'design.dart';
import 'kit.dart';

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

  /// Opens a saved snapshot for browsing.
  final Future<void> Function(String path) onOpen;
  final Future<void> Function()? onSave;
  final Future<void> Function() onImport;
  final VoidCallback? onLive;
  final Future<DesktopSnapshot> Function(String path) openSnapshot;

  @override
  State<SnapshotWorkspace> createState() => _SnapshotWorkspaceState();
}

class _SnapshotWorkspaceState extends State<SnapshotWorkspace> {
  static const _liveChoice = '@live';
  static const _filters = [
    ('all', '全部'),
    ('added', '新增'),
    ('removed', '删除'),
    ('changed', '修改'),
  ];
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
      final written = await DesktopActivity.instance.run(
        () => showCsvExportProgress(
          context,
          title: '导出快照差异',
          write: (progress, cancelled) => exportSnapshotDiffCsv(
            changes,
            destination,
            onProgress: progress,
            isCancelled: () => !mounted || cancelled(),
          ),
        ),
      );
      if (written != null && mounted) {
        VfToastHost.show(context, '已导出 ${countLabel(written)} 项差异。');
      }
    } catch (error) {
      if (mounted) VfToastHost.show(context, '无法导出差异。$error');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final rows = _filter == 'all'
        ? _changes
        : _changes.where((row) => row.kind == _filter).toList();
    return LayoutBuilder(
      builder: (context, limits) {
        final history = _history(c);
        final differences = _comparison(c, rows);
        if (limits.maxWidth < 730) {
          return Column(
            children: [
              Expanded(flex: 4, child: history),
              Divider(height: 1, thickness: 1, color: c.line),
              Expanded(flex: 5, child: differences),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(width: 272, child: history),
            VerticalDivider(width: 1, thickness: 1, color: c.line),
            Expanded(child: differences),
          ],
        );
      },
    );
  }

  /// Title row of a panel: a quiet heading with its actions on the right.
  Widget _panelHeader(
    WorkspaceColors c,
    String title, {
    List<Widget> actions = const [],
  }) {
    return SizedBox(
      height: 44,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: 16, end: 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.bodyStrong(c.ink),
              ),
            ),
            ...actions,
          ],
        ),
      ),
    );
  }

  Widget _history(WorkspaceColors c) {
    final live = widget.live;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _panelHeader(
          c,
          '快照',
          actions: [
            VfIconButton(
              icon: Icons.file_open_outlined,
              tooltip: '导入快照',
              onPressed: widget.loading
                  ? null
                  : () => unawaited(widget.onImport()),
            ),
            const SizedBox(width: 2),
            VfButton(
              label: '保存',
              primary: true,
              icon: Icons.add,
              onPressed: widget.onSave == null || widget.loading
                  ? null
                  : () => unawaited(widget.onSave!()),
            ),
          ],
        ),
        if (widget.onLive != null) ...[
          _row(
            c,
            icon: Icons.bolt_rounded,
            color: live == null ? c.tertiary : c.success,
            title: live?.summary.name ?? '设备索引',
            detail: live == null
                ? '未连接，实时数据不可用'
                : '${countLabel(live.summary.entries)} 项 · ${bytesLabel(live.summary.bytes)}',
            selected: widget.activePath == null,
            onTap: widget.loading ? null : widget.onLive,
          ),
          Divider(height: 1, thickness: 1, color: c.line),
        ],
        Expanded(
          child: widget.history.isEmpty
              ? const BlankState(
                  compact: true,
                  icon: Icons.inventory_2_outlined,
                  title: '还没有保存的快照',
                  detail: '同步完成后保存一份，即可离线浏览，或与实时索引比较。',
                )
              : ListView.builder(
                  itemCount: widget.history.length,
                  itemExtent: 52,
                  itemBuilder: (context, i) {
                    final item = widget.history[i];
                    final selected = item.path == widget.activePath;
                    return _row(
                      c,
                      key: ValueKey(item.path),
                      icon: Icons.history_rounded,
                      color: c.secondary,
                      title: item.name,
                      detail:
                          '${timeLabel(item.created)} · ${bytesLabel(item.bytes)}',
                      selected: selected,
                      onTap: widget.loading
                          ? null
                          : () => unawaited(widget.onOpen(item.path)),
                      trailing: selected
                          ? Icon(Icons.check_rounded, size: 15, color: c.ink)
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  /// One entry of the snapshot list: icon, name and a line of figures.
  Widget _row(
    WorkspaceColors c, {
    Key? key,
    required IconData icon,
    required Color color,
    required String title,
    required String detail,
    required bool selected,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    return Material(
      key: key,
      color: selected ? c.selection : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        hoverColor: c.hover,
        child: SizedBox(
          height: 52,
          child: Stack(
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16, end: 12),
                child: Row(
                  children: [
                    Icon(icon, size: 16, color: color),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: VfText.body(c.ink),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: VfText.caption(c.tertiary),
                          ),
                        ],
                      ),
                    ),
                    if (trailing != null) ...[
                      const SizedBox(width: 8),
                      trailing,
                    ],
                  ],
                ),
              ),
              if (selected)
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  width: 2,
                  child: ColoredBox(color: c.interactive),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _comparison(WorkspaceColors c, List<DesktopChange> rows) {
    final canCompare =
        _before != null && _after != null && _before != _after && !_comparing;
    final done = _baseline != null && _target != null;
    int count(String kind) => kind == 'all'
        ? _changes.length
        : _changes.where((row) => row.kind == kind).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _panelHeader(
          c,
          '对比变化',
          actions: [
            if (done)
              VfIconButton(
                icon: Icons.download_outlined,
                tooltip: _exporting ? '正在导出差异' : '导出全部差异为 CSV',
                onPressed: _exporting || _comparing ? null : _exportDiff,
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 16, end: 12),
          child: Row(
            children: [
              Text('基准', style: VfText.caption(c.tertiary)),
              const SizedBox(width: 6),
              Expanded(
                child: _choice(c, _before, [
                  for (final item in widget.history) (item.path, item.name),
                ], (v) => setState(() => _before = v)),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Icon(
                  Icons.arrow_right_alt_rounded,
                  size: 16,
                  color: c.tertiary,
                ),
              ),
              Text('对比', style: VfText.caption(c.tertiary)),
              const SizedBox(width: 6),
              Expanded(
                child: _choice(c, _after, [
                  if (widget.live case final live?)
                    (_liveChoice, live.summary.name),
                  for (final item in widget.history) (item.path, item.name),
                ], (v) => setState(() => _after = v)),
              ),
              const SizedBox(width: 8),
              VfButton(
                label: '比较',
                primary: true,
                onPressed: canCompare ? _compare : null,
              ),
            ],
          ),
        ),
        if (_comparing) ...[
          const SizedBox(height: 10),
          const LinearProgressIndicator(minHeight: 2),
        ],
        if (done) ...[
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: 16,
              end: 12,
              top: 8,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${_baseline!.name} → ${_target!.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: VfText.caption(c.tertiary),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  '${countLabel(rows.length)} 项',
                  style: VfText.caption(c.secondary),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: 16,
              end: 12,
              top: 8,
              bottom: 10,
            ),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (key, label) in _filters)
                  VfChipToggle(
                    label: '$label ${count(key)}',
                    selected: _filter == key,
                    onChanged: (_) => setState(() => _filter = key),
                  ),
              ],
            ),
          ),
        ] else
          const SizedBox(height: 12),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Text(_error!, style: VfText.caption(c.danger)),
          ),
        Divider(height: 1, thickness: 1, color: c.line),
        Expanded(
          child: !done || rows.isEmpty
              ? BlankState(
                  compact: true,
                  icon: Icons.compare_arrows_rounded,
                  title: !done ? '选择两份数据开始比较' : '这类变化没有条目',
                  detail: !done ? '基准与目标各选一份快照，目标也可以是当前实时索引。' : null,
                )
              : ListView.builder(
                  itemExtent: 32,
                  itemCount: rows.length,
                  itemBuilder: (context, i) => _changeRow(c, rows[i]),
                ),
        ),
      ],
    );
  }

  /// Snapshot picker. The choices carry the path as their value.
  Widget _choice(
    WorkspaceColors c,
    String? value,
    List<(String path, String name)> choices,
    ValueChanged<String> onChanged,
  ) {
    final options = <String, String>{
      if (value == null || !choices.any((item) => item.$1 == value)) '': '选择快照',
      for (final (path, name) in choices) path: name,
    };
    return VfSelect<String>(
      value: value ?? '',
      options: options,
      tooltip: value,
      onChanged: _comparing ? null : onChanged,
    );
  }

  Widget _changeRow(WorkspaceColors c, DesktopChange change) {
    final (label, color) = switch (change.kind) {
      'added' => ('新增', c.success),
      'removed' => ('删除', c.danger),
      _ => ('修改', c.warning),
    };
    final before = change.before;
    final after = change.after;
    String sizeOf(DesktopEntry? item) =>
        item == null || item.isDirectory ? '—' : bytesLabel(item.size);
    return Tooltip(
      message: change.path,
      waitDuration: const Duration(milliseconds: 700),
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: c.line)),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: Text(
                label,
                style: VfText.caption(color).copyWith(
                  fontWeight: FontWeight.w500,
                  fontVariations: const [FontVariation.weight(500)],
                ),
              ),
            ),
            Expanded(
              child: Text(
                change.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.body(c.ink),
              ),
            ),
            const SizedBox(width: 12),
            SizedBox(
              width: 80,
              child: Text(
                sizeOf(before),
                textAlign: TextAlign.right,
                style: VfText.caption(c.secondary),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: Icon(
                Icons.arrow_right_rounded,
                size: 13,
                color: c.tertiary,
              ),
            ),
            SizedBox(
              width: 80,
              child: Text(
                sizeOf(after),
                textAlign: TextAlign.right,
                style: VfText.caption(
                  before != null && after != null && before.size != after.size
                      ? c.ink
                      : c.secondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
