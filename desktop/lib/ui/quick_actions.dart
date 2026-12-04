import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'kit.dart';

class QuickAction {
  const QuickAction(this.label, this.icon, this.run, {this.keywords = ''});

  final String label;
  final IconData icon;
  final VoidCallback run;
  final String keywords;

  bool matches(Iterable<String> terms) {
    final text = '$label $keywords'.toLowerCase();
    return terms.every(text.contains);
  }
}

class QuickActionsDialog extends StatefulWidget {
  const QuickActionsDialog({super.key, required this.actions});

  final List<QuickAction> actions;

  @override
  State<QuickActionsDialog> createState() => _QuickActionsDialogState();
}

class _QuickActionsDialogState extends State<QuickActionsDialog> {
  static const _rowHeight = 38.0;
  final _scroll = ScrollController();
  late List<QuickAction> _matches = widget.actions;
  int _selected = 0;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _filter(String query) {
    final terms = query.toLowerCase().split(RegExp(r'\s+'));
    setState(() {
      _matches = widget.actions
          .where((action) => action.matches(terms))
          .toList();
      _selected = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _move(int delta) {
    if (_matches.isEmpty) return;
    setState(
      () => _selected = (_selected + delta).clamp(0, _matches.length - 1),
    );
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final top = _selected * _rowHeight;
    final offset = position.pixels;
    final bottom = top + _rowHeight;
    if (top < offset) {
      _scroll.jumpTo(top);
    } else if (bottom > offset + position.viewportDimension) {
      _scroll.jumpTo(
        (bottom - position.viewportDimension).clamp(
          0,
          position.maxScrollExtent,
        ),
      );
    }
  }

  void _open(QuickAction action) => Navigator.of(context).pop(action);

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return AlertDialog(
      alignment: const Alignment(0, -.52),
      titlePadding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
      contentPadding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      title: Row(
        children: [
          Expanded(child: Text('快捷操作', style: VfText.bodyStrong(c.ink))),
          VfIconButton(
            icon: Icons.close,
            tooltip: '关闭快捷操作',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        height: (MediaQuery.sizeOf(context).height * .54).clamp(170, 390),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                    _move(1),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                    _move(-1),
              },
              child: TextField(
                autofocus: true,
                style: VfText.body(c.ink),
                decoration: InputDecoration(
                  hintText: '搜索操作…',
                  prefixIcon: const Icon(Icons.search_rounded, size: 16),
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 36,
                    minHeight: 28,
                  ),
                ),
                onChanged: _filter,
                onSubmitted: (_) {
                  if (_matches.isNotEmpty) _open(_matches[_selected]);
                },
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: _matches.isEmpty
                  ? Center(
                      child: Text('没有匹配的操作', style: VfText.body(c.tertiary)),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      itemExtent: _rowHeight,
                      itemCount: _matches.length,
                      itemBuilder: (context, index) {
                        final action = _matches[index];
                        final selected = index == _selected;
                        return Material(
                          color: selected ? c.selection : Colors.transparent,
                          borderRadius: BorderRadius.circular(6),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            hoverColor: c.hover,
                            onTap: () => _open(action),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    action.icon,
                                    size: 16,
                                    color: selected ? c.ink : c.secondary,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      action.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: VfText.body(c.ink),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
            Text(
              '↑ ↓ 选择 · Enter 执行 · Esc 关闭',
              style: VfText.caption(c.tertiary),
            ),
          ],
        ),
      ),
    );
  }
}
