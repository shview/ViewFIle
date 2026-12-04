import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'design.dart';
import 'kit.dart';
import 'space_map.dart';

enum _SpaceSort { name, total, direct, parent, share, files }

class SpaceWorkspace extends StatefulWidget {
  const SpaceWorkspace({
    super.key,
    required this.index,
    required this.epoch,
    required this.revision,
    required this.initialFolder,
    required this.onBrowse,
    this.enabled = true,
  });

  final DesktopIndex index;
  final Object epoch;
  final int revision;
  final int initialFolder;
  final ValueChanged<int> onBrowse;
  final bool enabled;

  @override
  State<SpaceWorkspace> createState() => _SpaceWorkspaceState();
}

class _SpaceWorkspaceState extends State<SpaceWorkspace> {
  final _controller = ScrollController();
  final _cache = <int, DesktopSpace>{};
  final _requests = <int, int>{};
  final _expanded = <int>{0};
  List<_TreeRow>? _flatRows;
  int _requestId = 0;
  int _selected = 0;
  _SpaceSort _sort = _SpaceSort.total;
  bool _descending = true;
  String? _error;
  (int id, DateTime at)? _lastClick;

  @override
  void initState() {
    super.initState();
    _select(widget.initialFolder, notify: false);
    unawaited(_load(0));
  }

  @override
  void didUpdateWidget(covariant SpaceWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.epoch != oldWidget.epoch) {
      _cache.clear();
      _requests.clear();
      _flatRows = null;
      _expanded
        ..clear()
        ..add(0);
      _select(widget.initialFolder, notify: false);
    } else if (widget.initialFolder != oldWidget.initialFolder) {
      _select(widget.initialFolder, notify: false);
    }
    if (widget.epoch != oldWidget.epoch ||
        widget.revision != oldWidget.revision ||
        !oldWidget.enabled && widget.enabled) {
      _requests.clear();
      _flatRows = null;
      _expanded.removeWhere((id) => !_isFolder(id));
      _cache.removeWhere((id, _) => !_isFolder(id));
      if (!_isFolder(_selected)) _selected = 0;
      for (final path in {..._expanded, _selected}) {
        unawaited(_load(path, refresh: true));
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool _isFolder(int id) =>
      id == 0 || widget.index.entries[id]?.isDirectory == true;

  Future<void> _load(int id, {bool refresh = false}) async {
    if (!widget.enabled ||
        !_isFolder(id) ||
        _requests.containsKey(id) ||
        (!refresh && _cache.containsKey(id))) {
      return;
    }
    final request = ++_requestId;
    _requests[id] = request;
    try {
      final result = await widget.index.space(id);
      if (!mounted || _requests[id] != request) return;
      setState(() {
        _cache[id] = result;
        _flatRows = null;
        if (id == _selected) _error = null;
      });
    } catch (error) {
      if (mounted && _requests[id] == request && id == _selected) {
        setState(() => _error = error.toString());
      }
    } finally {
      if (_requests[id] == request) _requests.remove(id);
    }
  }

  List<int> _ancestors(int id) {
    final path = <int>[];
    final visited = <int>{};
    while (id != 0 && visited.add(id)) {
      final folder = widget.index.entries[id];
      if (folder == null) break;
      path.add(id);
      id = folder.parentId;
    }
    return [0, ...path.reversed];
  }

  String _folderName(int id) =>
      id == 0 ? '设备根目录' : widget.index.entries[id]?.name ?? '目录';

  void _select(int id, {bool notify = true, bool reveal = false}) {
    if (!_isFolder(id)) return;
    void change() {
      _selected = id;
      _error = null;
      if (reveal || !notify) {
        _expanded.addAll(_ancestors(id));
        _flatRows = null;
      }
    }

    if (notify) {
      setState(change);
    } else {
      change();
    }
    for (final folder in {..._expanded, id}) {
      unawaited(_load(folder));
    }
    if (reveal) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_controller.hasClients) return;
        final row = _rows().indexWhere((row) => row.id == id);
        if (row < 0) return;
        final y = (row * _rowHeight).clamp(
          0.0,
          _controller.position.maxScrollExtent,
        );
        if (y < _controller.offset ||
            y + _rowHeight >
                _controller.offset + _controller.position.viewportDimension) {
          _controller.jumpTo(y);
        }
      });
    }
  }

  void _toggle(int id) {
    setState(() {
      if (!_expanded.remove(id)) _expanded.add(id);
      _flatRows = null;
    });
    if (_expanded.contains(id)) unawaited(_load(id));
  }

  /// One click selects a folder; a second click on the same row within the
  /// double-click time unfolds it. Handling the pair here keeps the first
  /// click immediate.
  void _click(int id) {
    final now = DateTime.now();
    final previous = _lastClick;
    final twice =
        previous != null &&
        previous.$1 == id &&
        now.difference(previous.$2) < kDoubleTapTimeout;
    _lastClick = twice ? null : (id, now);
    twice ? _toggle(id) : _select(id);
  }

  List<DesktopSpaceRow> _sorted(DesktopSpace folder) {
    final rows = [...folder.children];
    rows.sort((a, b) {
      final primary = switch (_sort) {
        _SpaceSort.name => a.entry.name.toLowerCase().compareTo(
          b.entry.name.toLowerCase(),
        ),
        _SpaceSort.direct => a.direct.compareTo(b.direct),
        _SpaceSort.files => a.files.compareTo(b.files),
        _SpaceSort.parent ||
        _SpaceSort.total ||
        _SpaceSort.share => a.total.compareTo(b.total),
      };
      if (primary != 0) return _descending ? -primary : primary;
      return a.entry.name.toLowerCase().compareTo(b.entry.name.toLowerCase());
    });
    return rows;
  }

  List<_TreeRow> _rows() {
    if (_flatRows case final cached?) return cached;
    final root = _cache[0];
    final result = <_TreeRow>[];
    final queue = <_TreeRow>[
      _TreeRow(
        0,
        0,
        _folderName(0),
        root?.total,
        root?.direct,
        null,
        root?.files,
      ),
    ];
    while (queue.isNotEmpty) {
      final current = queue.removeLast();
      result.add(current);
      final folder = _cache[current.id];
      if (!_expanded.contains(current.id) || folder == null) continue;
      for (final child in _sorted(folder).reversed) {
        if (!_isFolder(child.entry.id)) continue;
        queue.add(
          _TreeRow(
            child.entry.id,
            current.depth + 1,
            child.entry.name,
            child.total,
            child.direct,
            folder.total,
            child.files,
          ),
        );
      }
    }
    return _flatRows = result;
  }

  void _sortBy(_SpaceSort sort) => setState(() {
    _flatRows = null;
    if (_sort == sort) {
      _descending = !_descending;
    } else {
      _sort = sort;
      _descending = sort != _SpaceSort.name;
    }
  });

  static const _rowHeight = 32.0;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return const SizedBox.shrink();
    final c = WorkspaceColors.of(context);
    final rows = _rows();
    final selected = _cache[_selected];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toolbar(c),
        Expanded(
          child: LayoutBuilder(
            builder: (context, limits) {
              final summary = _summary(c, selected);
              if (limits.maxWidth < 835) {
                return Column(
                  children: [
                    Expanded(flex: 6, child: _table(c, rows)),
                    Divider(height: 1, thickness: 1, color: c.line),
                    Expanded(flex: 5, child: summary),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: _table(c, rows)),
                  VerticalDivider(width: 1, thickness: 1, color: c.line),
                  SizedBox(
                    width: math.min(360, limits.maxWidth * .34),
                    child: summary,
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// Path of the selected folder, and the way back to the file list.
  Widget _toolbar(WorkspaceColors c) {
    final path = _ancestors(_selected);
    return SizedBox(
      height: 44,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            VfIconButton(
              icon: Icons.arrow_upward_rounded,
              tooltip: '返回上级目录',
              onPressed: path.length <= 1
                  ? null
                  : () => _select(path[path.length - 2], reveal: true),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: BreadcrumbStrip(
                child: Row(
                  children: [
                    for (var i = 0; i < path.length; i++) ...[
                      if (i > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: Icon(
                            Icons.chevron_right_rounded,
                            size: 14,
                            color: c.tertiary,
                          ),
                        ),
                      _crumb(
                        c,
                        _folderName(path[i]),
                        current: path[i] == _selected,
                        onPressed: () => _select(path[i], reveal: true),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            VfButton(
              label: '浏览文件',
              icon: Icons.folder_open_outlined,
              onPressed: () => widget.onBrowse(_selected),
            ),
          ],
        ),
      ),
    );
  }

  Widget _crumb(
    WorkspaceColors c,
    String label, {
    required bool current,
    required VoidCallback onPressed,
  }) {
    final style = VfText.body(current ? c.ink : c.secondary).copyWith(
      fontWeight: current ? FontWeight.w500 : FontWeight.w400,
      fontVariations: [FontVariation.weight(current ? 500 : 400)],
    );
    final text = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 220),
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
    if (current) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style,
        ),
      );
    }
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 26),
        padding: const EdgeInsets.symmetric(horizontal: 5),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: c.secondary,
        overlayColor: c.selection,
        textStyle: style,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ),
      child: text,
    );
  }

  /// The folder tree: every unfolded folder followed by its sub-folders.
  Widget _table(WorkspaceColors c, List<_TreeRow> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _panelHeader(c, '目录树'),
        Expanded(
          child: LayoutBuilder(
            builder: (context, limits) {
              final narrow = limits.maxWidth < 540;
              final compact = limits.maxWidth < 380;
              final sizeWidth = narrow ? 76.0 : 88.0;
              final parentWidth = narrow ? 76.0 : 88.0;
              final shareWidth = narrow ? 88.0 : 108.0;
              return Column(
                children: [
                  Container(
                    height: 32,
                    padding: const EdgeInsetsDirectional.only(end: 4),
                    decoration: BoxDecoration(
                      color: c.stripe,
                      border: Border(
                        top: BorderSide(color: c.line),
                        bottom: BorderSide(color: c.line),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsetsDirectional.only(
                              start: 12,
                            ),
                            child: _header(
                              c,
                              '文件夹',
                              _SpaceSort.name,
                              alignStart: true,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: sizeWidth,
                          child: _header(c, '递归大小', _SpaceSort.total),
                        ),
                        if (!compact)
                          SizedBox(
                            width: sizeWidth,
                            child: _header(c, '直接大小', _SpaceSort.direct),
                          ),
                        if (!compact)
                          SizedBox(
                            width: parentWidth,
                            child: _header(c, '父目录大小', _SpaceSort.parent),
                          ),
                        SizedBox(
                          width: shareWidth,
                          child: _header(c, '父目录占比', _SpaceSort.share),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      controller: _controller,
                      itemCount: rows.length,
                      itemExtent: _rowHeight,
                      itemBuilder: (context, i) => _treeRow(
                        c,
                        rows[i],
                        sizeWidth: sizeWidth,
                        parentWidth: parentWidth,
                        shareWidth: shareWidth,
                        compact: compact,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _panelHeader(WorkspaceColors c, String title) => SizedBox(
    height: 40,
    child: Padding(
      padding: const EdgeInsetsDirectional.only(start: 12, end: 8),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: VfText.bodyStrong(c.ink),
        ),
      ),
    ),
  );

  Widget _header(
    WorkspaceColors c,
    String title,
    _SpaceSort sort, {
    bool alignStart = false,
  }) {
    final selected = sort == _sort;
    final numeric = !alignStart;
    return InkWell(
      onTap: () => _sortBy(sort),
      overlayColor: WidgetStatePropertyAll(c.selection),
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          start: alignStart ? 0 : 1,
          end: alignStart ? 1 : 6,
        ),
        child: Row(
          mainAxisAlignment: numeric
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          children: [
            if (numeric && selected) _sortArrow(c),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.label(selected ? c.ink : c.secondary),
              ),
            ),
            if (!numeric && selected) ...[
              const SizedBox(width: 2),
              _sortArrow(c),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sortArrow(WorkspaceColors c) => Icon(
    _descending ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded,
    size: 11,
    color: c.ink,
  );

  Widget _treeRow(
    WorkspaceColors c,
    _TreeRow row, {
    required double sizeWidth,
    required double parentWidth,
    required double shareWidth,
    required bool compact,
  }) {
    final isSelected = _selected == row.id;
    final folder = _cache[row.id];
    final empty = folder?.children.isEmpty == true;
    final expanded = _expanded.contains(row.id);
    final visibleDepth = row.depth.clamp(0, 6);
    return Material(
      key: ValueKey(row.id),
      color: isSelected ? c.selection : Colors.transparent,
      child: InkWell(
        onTap: () => _click(row.id),
        hoverColor: isSelected ? c.selectionStrong : c.hover,
        child: Stack(
          children: [
            Container(
              height: _rowHeight,
              padding: const EdgeInsetsDirectional.only(end: 8),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.line)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        SizedBox(width: 8 + visibleDepth * 14.0),
                        SizedBox(
                          width: 20,
                          child: empty ? null : _expander(row.id, expanded),
                        ),
                        Icon(Icons.folder_rounded, size: 16, color: c.folder),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Tooltip(
                            message: widget.index.pathOf(row.id),
                            waitDuration: const Duration(milliseconds: 700),
                            child: Text(
                              row.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: VfText.bodyMedium(c.ink),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _value(c, row.total, sizeWidth),
                  if (!compact) _value(c, row.direct, sizeWidth),
                  if (!compact) _value(c, row.parent, parentWidth),
                  _ratio(c, row.ratio, shareWidth),
                ],
              ),
            ),
            if (isSelected)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 1,
                width: 2,
                child: IgnorePointer(child: ColoredBox(color: c.interactive)),
              ),
          ],
        ),
      ),
    );
  }

  /// Chevron in front of a folder with children; its taps never select the row.
  Widget _expander(int id, bool expanded) {
    final c = WorkspaceColors.of(context);
    return Tooltip(
      message: expanded ? '收起目录' : '展开目录',
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _toggle(id),
          child: Center(
            child: Icon(
              expanded
                  ? Icons.keyboard_arrow_down_rounded
                  : Icons.keyboard_arrow_right_rounded,
              size: 16,
              color: c.secondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _value(WorkspaceColors c, int? value, double width) => SizedBox(
    width: width,
    child: Padding(
      padding: const EdgeInsetsDirectional.only(start: 2, end: 6),
      child: Text(
        value != null ? bytesLabel(value) : '—',
        textAlign: TextAlign.right,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: VfText.caption(c.ink),
      ),
    ),
  );

  Widget _ratio(WorkspaceColors c, double? value, double width) => SizedBox(
    width: width,
    child: Padding(
      padding: const EdgeInsetsDirectional.only(start: 6, end: 6),
      child: Row(
        children: [
          Expanded(
            child: value == null
                ? const SizedBox.shrink()
                : ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: value.clamp(0.0, 1.0),
                      color: c.isDark
                          ? c.secondary
                          : c.ink.withValues(alpha: 0.34),
                      backgroundColor: c.line,
                      minHeight: 4,
                    ),
                  ),
          ),
          const SizedBox(width: 5),
          Text(
            value == null ? '—' : percentLabel(value),
            style: VfText.caption(c.secondary),
          ),
        ],
      ),
    ),
  );

  /// Selected folder: headline figures, the tree-map of its children and a
  /// legend for the largest of them.
  Widget _summary(WorkspaceColors c, DesktopSpace? selected) {
    if (selected == null) {
      return _error == null
          ? const Center(
              child: SizedBox(
                width: 120,
                child: LinearProgressIndicator(minHeight: 2),
              ),
            )
          : BlankState(
              compact: true,
              icon: Icons.error_outline_rounded,
              title: '无法计算目录大小',
              detail: _error,
              action: VfButton(
                label: '重试',
                onPressed: () => _load(_selected, refresh: true),
              ),
            );
    }
    final tiles = _tiles(c, selected);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: LayoutBuilder(
        builder: (context, limits) {
          final small = limits.maxHeight < 314;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                _folderName(_selected),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.caption(c.tertiary),
              ),
              const SizedBox(height: 2),
              Text(
                bytesLabel(selected.total),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.stat(c.ink),
              ),
              const SizedBox(height: 2),
              Text(
                '直接 ${bytesLabel(selected.direct)} · ${countLabel(selected.files)} 个文件',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.caption(c.secondary),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: SpaceMap(
                  tiles: tiles,
                  total: selected.total,
                  onOpen: (id) => _select(id, reveal: true),
                ),
              ),
              if (!small) ...[
                const SizedBox(height: 10),
                for (final tile in tiles.take(limits.maxHeight < 410 ? 2 : 4))
                  _legend(c, tile, selected.total),
              ],
            ],
          );
        },
      ),
    );
  }

  /// Largest children first along the tree-map ramp; loose files and the
  /// long tail of small folders get neutral tiles.
  List<SpaceTile> _tiles(WorkspaceColors c, DesktopSpace selected) {
    final palette = c.ramp.reversed.toList();
    final bySize = selected.children.where((e) => e.total > 0).toList()
      ..sort((a, b) => b.total.compareTo(a.total));
    var consumed = selected.direct;
    final tiles = <SpaceTile>[
      for (var i = 0; i < math.min(bySize.length, palette.length); i++)
        SpaceTile(
          name: bySize[i].entry.name,
          bytes: bySize[i].total,
          color: palette[i],
          folderId: bySize[i].entry.id,
        ),
    ];
    for (final tile in tiles) {
      consumed += tile.bytes;
    }
    if (selected.direct > 0) {
      tiles.add(
        SpaceTile(
          name: '本级文件',
          bytes: selected.direct,
          color: c.isDark ? const Color(0xff2a2a2e) : const Color(0xffe4e4e7),
        ),
      );
    }
    if (consumed < selected.total) {
      tiles.add(
        SpaceTile(
          name: '其余子目录',
          bytes: selected.total - consumed,
          color: c.isDark ? const Color(0xff202023) : const Color(0xffececee),
        ),
      );
    }
    tiles.sort((a, b) => b.bytes.compareTo(a.bytes));
    return tiles;
  }

  Widget _legend(WorkspaceColors c, SpaceTile tile, int total) {
    final id = tile.folderId;
    return InkWell(
      onTap: id == null ? null : () => _select(id, reveal: true),
      hoverColor: c.hover,
      child: SizedBox(
        height: 24,
        child: Row(
          children: [
            SizedBox(
              width: 8,
              height: 8,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: tile.color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tile.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.caption(c.ink),
              ),
            ),
            const SizedBox(width: 8),
            Text(bytesLabel(tile.bytes), style: VfText.caption(c.secondary)),
            const SizedBox(width: 8),
            SizedBox(
              width: 48,
              child: Text(
                percentLabel(total == 0 ? 0 : tile.bytes / total),
                textAlign: TextAlign.right,
                style: VfText.caption(c.secondary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TreeRow {
  const _TreeRow(
    this.id,
    this.depth,
    this.name,
    this.total,
    this.direct,
    this.parent,
    this.files,
  );

  final int id;
  final int depth;
  final String name;
  final int? total;
  final int? direct;
  final int? parent;
  final int? files;

  double? get ratio =>
      parent == null || parent! <= 0 || total == null ? null : total! / parent!;
}
