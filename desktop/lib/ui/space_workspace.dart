import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'design.dart';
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
  WorkspaceColors get p => WorkspaceColors.of(context);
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

  static const _rowHeight = 33.0;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return const SizedBox.shrink();
    final rows = _rows();
    final selected = _cache[_selected];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _breadcrumb(),
        SizedBox(height: 11),
        Expanded(
          child: LayoutBuilder(
            builder: (context, limits) {
              final sidebar = _summary(selected);
              if (limits.maxWidth < 835) {
                return Column(
                  children: [
                    Expanded(flex: 6, child: _table(rows)),
                    SizedBox(height: 10),
                    Expanded(flex: 5, child: sidebar),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: _table(rows)),
                  SizedBox(width: 12),
                  SizedBox(
                    width: math.min(350, limits.maxWidth * .34),
                    child: sidebar,
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _breadcrumb() {
    final path = _ancestors(_selected);
    return Row(
      children: [
        IconButton(
          onPressed: path.length <= 1
              ? null
              : () => _select(path[path.length - 2], reveal: true),
          tooltip: '返回上级目录',
          icon: Icon(Icons.arrow_upward_rounded, size: 19),
        ),
        Expanded(
          child: BreadcrumbStrip(
            child: Row(
              children: [
                for (var i = 0; i < path.length; i++) ...[
                  if (i > 0)
                    Icon(Icons.chevron_right, size: 15, color: p.secondary),
                  TextButton(
                    onPressed: path[i] == _selected
                        ? null
                        : () => _select(path[i], reveal: true),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: 180),
                      child: Text(
                        _folderName(path[i]),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: path[i] == _selected ? p.ink : p.teal,
                          fontWeight: path[i] == _selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: () => widget.onBrowse(_selected),
          icon: Icon(Icons.folder_open_outlined, size: 16),
          label: Text('浏览文件'),
        ),
      ],
    );
  }

  Widget _table(List<_TreeRow> rows) {
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(13, 9, 13, 8),
            child: Text(
              '目录树',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, limits) {
                final narrow = limits.maxWidth < 540;
                final compact = limits.maxWidth < 380;
                final sizeWidth = narrow ? 67.0 : 80.0;
                final parentWidth = narrow ? 70.0 : 88.0;
                final shareWidth = narrow ? 74.0 : 102.0;
                return Column(
                  children: [
                    ColoredBox(
                      color: p.background,
                      child: SizedBox(
                        height: 36,
                        child: Row(
                          children: [
                            Expanded(
                              child: _header(
                                '文件夹',
                                _SpaceSort.name,
                                alignStart: true,
                              ),
                            ),
                            SizedBox(
                              width: sizeWidth,
                              child: _header('递归大小', _SpaceSort.total),
                            ),
                            if (!compact)
                              SizedBox(
                                width: sizeWidth,
                                child: _header('直接大小', _SpaceSort.direct),
                              ),
                            if (!compact)
                              SizedBox(
                                width: parentWidth,
                                child: _header('父目录大小', _SpaceSort.parent),
                              ),
                            SizedBox(
                              width: shareWidth,
                              child: _header('父目录占比', _SpaceSort.share),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        controller: _controller,
                        itemCount: rows.length,
                        itemExtent: _rowHeight,
                        itemBuilder: (context, i) {
                          final row = rows[i];
                          final isSelected = _selected == row.id;
                          final folder = _cache[row.id];
                          final visibleDepth = row.depth.clamp(0, 6);
                          return Material(
                            key: ValueKey(row.id),
                            color: isSelected
                                ? p.selection
                                : (i.isOdd ? p.stripe : p.surface),
                            child: InkWell(
                              onTap: () => _select(row.id),
                              onDoubleTap: () => _toggle(row.id),
                              focusColor: p.accent.withValues(alpha: .29),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        SizedBox(
                                          width: 7 + visibleDepth * 13.0,
                                        ),
                                        SizedBox(
                                          width: 25,
                                          child: IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            padding: EdgeInsets.zero,
                                            tooltip: _expanded.contains(row.id)
                                                ? '收起目录'
                                                : '展开目录',
                                            onPressed:
                                                folder?.children.isEmpty == true
                                                ? null
                                                : () => _toggle(row.id),
                                            icon: Icon(
                                              folder?.children.isEmpty == true
                                                  ? Icons.horizontal_rule
                                                  : _expanded.contains(row.id)
                                                  ? Icons.expand_more
                                                  : Icons.chevron_right,
                                              color: p.secondary,
                                              size: 17,
                                            ),
                                          ),
                                        ),
                                        Icon(
                                          _expanded.contains(row.id)
                                              ? Icons.folder_open
                                              : Icons.folder_outlined,
                                          size: 17,
                                          color: isSelected
                                              ? p.teal
                                              : p.secondary,
                                        ),
                                        SizedBox(width: 7),
                                        Expanded(
                                          child: Tooltip(
                                            message: widget.index.pathOf(
                                              row.id,
                                            ),
                                            child: Text(
                                              row.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: isSelected
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  _value(row.total, sizeWidth),
                                  if (!compact) _value(row.direct, sizeWidth),
                                  if (!compact) _value(row.parent, parentWidth),
                                  _ratio(row.ratio, shareWidth),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(String title, _SpaceSort sort, {bool alignStart = false}) {
    return InkWell(
      onTap: () => _sortBy(sort),
      focusColor: p.accent.withValues(alpha: .32),
      child: Padding(
        padding: EdgeInsets.only(
          left: alignStart ? 13 : 1,
          right: alignStart ? 1 : 5,
        ),
        child: Row(
          mainAxisAlignment: alignStart
              ? MainAxisAlignment.start
              : MainAxisAlignment.end,
          children: [
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 11,
                  color: sort == _sort ? p.teal : p.secondary,
                ),
              ),
            ),
            if (sort == _sort)
              Icon(
                _descending ? Icons.arrow_drop_down : Icons.arrow_drop_up,
                size: 15,
                color: p.teal,
              ),
          ],
        ),
      ),
    );
  }

  Widget _value(int? value, double width) => SizedBox(
    width: width,
    child: Padding(
      padding: EdgeInsets.only(right: 7),
      child: Text(
        value != null ? bytesLabel(value) : '—',
        textAlign: TextAlign.right,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: metricStyle.copyWith(fontSize: 12, color: p.ink),
      ),
    ),
  );

  Widget _ratio(double? value, double width) => SizedBox(
    width: width,
    child: Padding(
      padding: EdgeInsets.symmetric(horizontal: 5),
      child: Row(
        children: [
          Expanded(
            child: value == null
                ? SizedBox.shrink()
                : ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: value.clamp(0.0, 1.0),
                      color: value >= .5 ? p.teal : p.bar,
                      backgroundColor: p.line,
                      minHeight: 5,
                    ),
                  ),
          ),
          SizedBox(width: 4),
          Text(
            value == null ? '—' : percentLabel(value),
            style: metricStyle.copyWith(color: p.secondary, fontSize: 11),
          ),
        ],
      ),
    ),
  );

  Widget _summary(DesktopSpace? selected) {
    if (selected == null) {
      return _Panel(
        child: _error == null
            ? Center(child: CircularProgressIndicator(strokeWidth: 2))
            : BlankState(
                icon: Icons.error_outline,
                title: '无法计算目录大小',
                detail: _error,
                action: OutlinedButton(
                  onPressed: () => _load(_selected, refresh: true),
                  child: Text('重试'),
                ),
              ),
      );
    }
    final tiles = _tiles(selected);
    return _Panel(
      child: LayoutBuilder(
        builder: (context, limits) {
          final small = limits.maxHeight < 314;
          return Padding(
            padding: EdgeInsets.all(small ? 10 : 13),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _folderName(_selected),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: p.secondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                SizedBox(height: 2),
                Text(
                  bytesLabel(selected.total),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: metricStyle.copyWith(
                    fontSize: small ? 21 : 30,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '直接 ${bytesLabel(selected.direct)}',
                        overflow: TextOverflow.ellipsis,
                        style: metricStyle.copyWith(
                          fontSize: 11,
                          color: p.secondary,
                        ),
                      ),
                    ),
                    Text(
                      '${countLabel(selected.files)} 个文件',
                      style: metricStyle.copyWith(
                        fontSize: 11,
                        color: p.secondary,
                      ),
                    ),
                  ],
                ),
                SizedBox(height: small ? 7 : 12),
                Expanded(
                  child: SpaceMap(
                    tiles: tiles,
                    total: selected.total,
                    onOpen: (id) => _select(id, reveal: true),
                  ),
                ),
                if (!small) ...[
                  SizedBox(height: 7),
                  for (final tile in tiles.take(limits.maxHeight < 410 ? 2 : 4))
                    _legend(tile, selected.total),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  List<SpaceTile> _tiles(DesktopSpace selected) {
    final palette = p.dark
        ? const [
            Color(0xff285e58),
            Color(0xff315460),
            Color(0xff3a5d51),
            Color(0xff35546b),
            Color(0xff74542f),
            Color(0xff4b726a),
            Color(0xff4b6245),
            Color(0xff715746),
            Color(0xff4c6068),
          ]
        : const [
            Color(0xff126b61),
            Color(0xff477b8a),
            Color(0xffb4d0c0),
            Color(0xff2b5563),
            Color(0xffe5ab5c),
            Color(0xff80aa9e),
            Color(0xff5b775a),
            Color(0xffb4916b),
            Color(0xff506970),
          ];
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
          color: p.dark ? const Color(0xff395560) : const Color(0xffb0c3cc),
        ),
      );
    }
    if (consumed < selected.total) {
      tiles.add(
        SpaceTile(
          name: '其余子目录',
          bytes: selected.total - consumed,
          color: p.dark ? const Color(0xff354a43) : const Color(0xffccd8cf),
        ),
      );
    }
    tiles.sort((a, b) => b.bytes.compareTo(a.bytes));
    return tiles;
  }

  Widget _legend(SpaceTile tile, int total) {
    final id = tile.folderId;
    return InkWell(
      onTap: id == null ? null : () => _select(id, reveal: true),
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            SizedBox(width: 8, height: 8, child: ColoredBox(color: tile.color)),
            SizedBox(width: 7),
            Expanded(
              child: Text(
                tile.name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11),
              ),
            ),
            SizedBox(width: 5),
            Text(
              bytesLabel(tile.bytes),
              style: metricStyle.copyWith(fontSize: 11, color: p.secondary),
            ),
            SizedBox(width: 8),
            Text(
              percentLabel(total == 0 ? 0 : tile.bytes / total),
              style: metricStyle.copyWith(fontSize: 11, color: p.secondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Card.outlined(child: child);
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
