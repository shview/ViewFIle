import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AlertDialog(
      alignment: const Alignment(0, -.52),
      titlePadding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
      contentPadding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
      title: Row(
        children: [
          Expanded(child: Text('快捷操作', style: theme.textTheme.titleMedium)),
          IconButton(
            tooltip: '关闭快捷操作',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close, size: 17),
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
                decoration: const InputDecoration(
                  hintText: '搜索操作…',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: _filter,
                onSubmitted: (_) {
                  if (_matches.isNotEmpty) _open(_matches[_selected]);
                },
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _matches.isEmpty
                  ? const Center(child: Text('没有匹配的操作'))
                  : ListView.builder(
                      controller: _scroll,
                      itemExtent: _rowHeight,
                      itemCount: _matches.length,
                      itemBuilder: (context, index) {
                        final action = _matches[index];
                        return ListTile(
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                          selected: index == _selected,
                          selectedTileColor: colors.secondaryContainer,
                          selectedColor: colors.onSecondaryContainer,
                          leading: Icon(action.icon, size: 19),
                          title: Text(action.label),
                          onTap: () => _open(action),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
            Text(
              '↑ ↓ 选择 · Enter 执行 · Esc 关闭',
              style: theme.textTheme.labelSmall,
            ),
          ],
        ),
      ),
    );
  }
}
