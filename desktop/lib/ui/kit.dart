import 'dart:async';

import 'package:flutter/material.dart';

import '../core/window_chrome.dart';
import 'design.dart';

/// Applies the enclosing theme to the native title bar whenever it changes.
class TitleBarSync extends StatefulWidget {
  const TitleBarSync({super.key, required this.child});

  final Widget child;

  @override
  State<TitleBarSync> createState() => _TitleBarSyncState();
}

class _TitleBarSyncState extends State<TitleBarSync> {
  Color? _chrome;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final colors = WorkspaceColors.of(context);
    if (_chrome == colors.chrome) return;
    _chrome = colors.chrome;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = WorkspaceColors.of(context);
      _chrome = current.chrome;
      WindowChrome.apply(
        dark: current.isDark,
        background: current.chrome,
        foreground: current.ink,
      );
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Shared building blocks for the desktop workspaces. Everything that draws
/// chrome in more than one place lives here so the three workspaces stay
/// visually one product.

/// Square, borderless icon button. [active] marks a control that is toggled on.
class VfIconButton extends StatelessWidget {
  const VfIconButton({
    super.key,
    required this.icon,
    this.tooltip,
    this.onPressed,
    this.active = false,
    this.size = 28,
    this.iconSize,
  });

  final IconData icon;
  final String? tooltip;
  final VoidCallback? onPressed;
  final bool active;
  final double size;
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final enabled = onPressed != null;
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        minimumSize: Size.square(size),
        fixedSize: Size.square(size),
        maximumSize: Size.square(size),
        padding: EdgeInsets.zero,
        iconSize: iconSize ?? 16,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: !enabled
            ? c.tertiary
            : active
            ? c.ink
            : c.secondary,
        backgroundColor: active && enabled ? c.selection : Colors.transparent,
        overlayColor: c.selection,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      icon: Icon(icon),
    );
  }
}

/// 16px checkbox without Material's padding, so table rows stay compact.
class VfCheckbox extends StatelessWidget {
  const VfCheckbox({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Semantics(
      label: semanticLabel,
      checked: value,
      child: MouseRegion(
        cursor: onChanged == null
            ? MouseCursor.defer
            : SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onChanged == null ? null : () => onChanged!(!value),
          child: SizedBox(
            width: 16,
            height: 16,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: value ? c.interactive : Colors.transparent,
                border: Border.all(
                  color: value ? c.interactive : c.lineStrong,
                  width: 1.5,
                ),
                borderRadius: BorderRadius.circular(4),
              ),
              child: value
                  ? Icon(Icons.check, size: 11, color: c.onInteractive)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

/// Keyboard shortcut hint, e.g. "Ctrl K".
class VfKbd extends StatelessWidget {
  const VfKbd(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: c.raised,
        border: Border.all(color: c.lineStrong),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(label, style: VfText.micro(c.secondary)),
    );
  }
}

/// Small uppercase-style heading above a group, in the sidebar or a panel.
class VfSectionLabel extends StatelessWidget {
  const VfSectionLabel(this.label, {super.key, this.padding = 8});

  final String label;
  final double padding;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return SizedBox(
      height: 28,
      child: Padding(
        padding: EdgeInsets.fromLTRB(padding, 8, padding, 6),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: VfText.label(c.tertiary),
          ),
        ),
      ),
    );
  }
}

/// Sidebar entry. [selected] is the workspace or folder that is open.
class VfNavItem extends StatelessWidget {
  const VfNavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onPressed,
    this.compact = false,
    this.tooltip,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onPressed;
  final bool compact;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Tooltip(
      message: tooltip ?? label,
      excludeFromSemantics: true,
      child: Semantics(
        label: compact ? label : null,
        selected: selected,
        button: true,
        child: TextButton(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            alignment: compact ? Alignment.center : Alignment.centerLeft,
            padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 8),
            minimumSize: Size(compact ? 36 : 0, 30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            backgroundColor: selected ? c.selection : Colors.transparent,
            foregroundColor: selected ? c.ink : c.secondary,
            disabledForegroundColor: c.tertiary,
            overlayColor: c.selection,
            textStyle: VfText.body(selected ? c.ink : c.secondary).copyWith(
              fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
              fontVariations: [FontVariation.weight(selected ? 500 : 400)],
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          child: Row(
            mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
            children: [
              Icon(icon, size: 16),
              if (!compact) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Icon-only segmented control, one option per segment.
class VfSegmented<T> extends StatelessWidget {
  const VfSegmented({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final T value;
  final List<(T, IconData, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.sunken,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        children: [
          for (final (item, icon, label) in options)
            Expanded(
              child: Semantics(
                label: label,
                selected: item == value,
                button: true,
                child: Tooltip(
                  message: label,
                  excludeFromSemantics: true,
                  child: InkWell(
                    onTap: () => onChanged(item),
                    borderRadius: BorderRadius.circular(5),
                    hoverColor: c.hover,
                    child: Container(
                      height: 26,
                      decoration: BoxDecoration(
                        color: item == value
                            ? c.background
                            : Colors.transparent,
                        border: item == value
                            ? Border.all(color: c.line)
                            : null,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Icon(
                        icon,
                        size: 14,
                        color: item == value ? c.ink : c.tertiary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class VfStatusDot extends StatelessWidget {
  const VfStatusDot(this.color, {super.key, this.size = 6});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    child: SizedBox.square(dimension: size),
  );
}

/// Quiet item count, e.g. "22 项".
class VfCount extends StatelessWidget {
  const VfCount(this.label, {super.key, this.color});

  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Text(label, style: VfText.caption(color ?? c.tertiary));
  }
}

/// Menu entry with the shared height and a leading slot for a check mark.
class VfMenuItem<T> extends StatelessWidget {
  const VfMenuItem({
    super.key,
    required this.label,
    required this.onPressed,
    this.value,
    this.selected = false,
    this.enabled = true,
    this.leading,
    this.closeOnActivate = true,
    this.autofocus = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final T? value;
  final bool selected;
  final bool enabled;
  final Widget? leading;
  final bool closeOnActivate;

  /// Pulls focus into the menu when it opens, so Escape and the arrow keys
  /// reach it even when it was opened by a pointer.
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return MenuItemButton(
      autofocus: autofocus,
      onPressed: enabled ? onPressed : null,
      closeOnActivate: closeOnActivate,
      leadingIcon:
          leading ??
          (selected ? Icon(Icons.check, size: 15, color: c.ink) : null),
      style: _menuItemStyle(c),
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }
}

ButtonStyle _menuItemStyle(WorkspaceColors c) => ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(0, 30)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
  textStyle: WidgetStatePropertyAll(VfText.body(c.ink)),
  foregroundColor: WidgetStateProperty.resolveWith(
    (states) => states.contains(WidgetState.disabled) ? c.tertiary : c.ink,
  ),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
  ),
);

ButtonStyle _quietStyle(
  WorkspaceColors c, {
  bool open = false,
  bool danger = false,
}) => ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  visualDensity: VisualDensity.compact,
  foregroundColor: WidgetStateProperty.resolveWith(
    (states) => states.contains(WidgetState.disabled)
        ? c.tertiary
        : open || states.contains(WidgetState.hovered)
        ? danger
              ? c.danger
              : c.ink
        : danger
        ? c.danger
        : c.secondary,
  ),
  backgroundColor: WidgetStateProperty.resolveWith(
    (states) => open || states.contains(WidgetState.hovered)
        ? c.hover
        : Colors.transparent,
  ),
  overlayColor: WidgetStatePropertyAll(c.selection),
  textStyle: WidgetStatePropertyAll(VfText.caption(c.ink)),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
  ),
);

/// Text button that only shows a background on hover or while [open].
class VfQuietButton extends StatelessWidget {
  const VfQuietButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.open = false,
    this.tooltip,
    this.danger = false,
  });

  final VoidCallback? onPressed;
  final Widget child;
  final bool open;
  final String? tooltip;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final button = TextButton(
      onPressed: onPressed,
      style: _quietStyle(c, open: open, danger: danger),
      child: child,
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// Compact dropdown for filter rows. Reads as text until it is hovered.
class VfSelect<T> extends StatelessWidget {
  const VfSelect({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.tooltip,
    this.prefix = '',
  });

  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final String? tooltip;

  /// Shown in front of the value while the menu is closed, e.g. "范围：".
  final String prefix;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final label = options[value] ?? options.values.first;
    return MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: [
        for (final option in options.entries)
          VfMenuItem<T>(
            autofocus: true,
            label: option.value,
            selected: option.key == value,
            onPressed: () => onChanged?.call(option.key),
          ),
      ],
      builder: (context, controller, _) => VfQuietButton(
        open: controller.isOpen,
        tooltip: tooltip,
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(prefix + label),
            const SizedBox(width: 2),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 14,
              color: c.tertiary,
            ),
          ],
        ),
      ),
    );
  }
}

/// Filled search field that turns into an outlined field while focused.
class VfSearchField extends StatefulWidget {
  const VfSearchField({
    super.key,
    this.controller,
    this.focusNode,
    this.hintText,
    this.onChanged,
    this.onSubmitted,
    this.trailing,
    this.prefix,
  });

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final Widget? trailing;
  final Widget? prefix;

  @override
  State<VfSearchField> createState() => _VfSearchFieldState();
}

class _VfSearchFieldState extends State<VfSearchField> {
  late final FocusNode _focus =
      widget.focusNode ?? FocusNode(debugLabel: 'vf-search');
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_refresh);
  }

  @override
  void dispose() {
    _focus.removeListener(_refresh);
    if (widget.focusNode == null) _focus.dispose();
    super.dispose();
  }

  void _refresh() => setState(() => _focused = _focus.hasFocus);

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(8),
    borderSide: BorderSide(color: color),
  );

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        boxShadow: _focused
            ? [
                BoxShadow(
                  color: c.focus.withValues(alpha: .16),
                  spreadRadius: 3,
                  blurRadius: 0,
                ),
              ]
            : null,
      ),
      child: TextField(
        controller: widget.controller,
        focusNode: _focus,
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
        style: VfText.body(c.ink),
        cursorHeight: 16,
        cursorWidth: 1.5,
        decoration: InputDecoration(
          hintText: widget.hintText,
          filled: true,
          fillColor: _focused ? c.background : c.sunken,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 6,
          ),
          prefixIcon: widget.prefix,
          prefixIconConstraints: const BoxConstraints(
            minWidth: 30,
            minHeight: 0,
          ),
          suffixIcon: widget.trailing,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 0,
            minHeight: 0,
          ),
          enabledBorder: _border(_focused ? c.lineStrong : Colors.transparent),
          focusedBorder: _border(c.lineStrong),
        ),
      ),
    );
  }
}

/// Label and value on one line, for the details panel.
class VfProperty extends StatelessWidget {
  const VfProperty(
    this.label,
    this.value, {
    super.key,
    this.selectable = false,
  });

  final String label;
  final String value;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final valueText = selectable
        ? SelectableText(
            value,
            minLines: 1,
            maxLines: 4,
            style: VfText.caption(c.ink),
          )
        : Text(value, style: VfText.caption(c.ink));
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(label, style: VfText.caption(c.tertiary)),
          ),
          Expanded(child: valueText),
        ],
      ),
    );
  }
}

/// Compact text button; [primary] fills it with the ink colour.
class VfButton extends StatelessWidget {
  const VfButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool primary;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final style = ButtonStyle(
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: WidgetStatePropertyAll(Size(0, primary ? 30 : 28)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 10),
      ),
      iconSize: const WidgetStatePropertyAll(14),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      textStyle: WidgetStatePropertyAll(
        VfText.label(primary ? c.onInteractive : c.ink),
      ),
    );
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[Icon(icon), const SizedBox(width: 5)],
        Text(label),
      ],
    );
    return primary
        ? FilledButton(style: style, onPressed: onPressed, child: content)
        : OutlinedButton(style: style, onPressed: onPressed, child: content);
  }
}

/// Small outlined on/off switch for filter rows.
class VfChipToggle extends StatelessWidget {
  const VfChipToggle({
    super.key,
    required this.label,
    required this.selected,
    required this.onChanged,
  });

  final String label;
  final bool selected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Semantics(
      button: true,
      toggled: selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onChanged(!selected),
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 9),
            decoration: BoxDecoration(
              color: selected ? c.selection : Colors.transparent,
              border: Border.all(color: selected ? c.lineStrong : c.line),
              borderRadius: BorderRadius.circular(5),
            ),
            // Without a width factor the label would stretch to the row.
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Text(
                label,
                style: VfText.caption(selected ? c.ink : c.secondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Icon button that opens a menu built from [VfMenuItem]s.
class VfMenuButton extends StatelessWidget {
  const VfMenuButton({
    super.key,
    required this.icon,
    required this.menuChildren,
    this.tooltip,
    this.active = false,
    this.enabled = true,
  });

  final IconData icon;
  final List<Widget> menuChildren;
  final String? tooltip;
  final bool active;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: menuChildren,
      builder: (context, controller, _) => VfIconButton(
        icon: icon,
        tooltip: tooltip,
        active: active || controller.isOpen,
        onPressed: !enabled
            ? null
            : () => controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}

/// Quiet button with arbitrary content that opens a menu of [VfMenuItem]s.
class VfMenuAnchor extends StatelessWidget {
  const VfMenuAnchor({
    super.key,
    required this.child,
    required this.menuChildren,
    this.tooltip,
    this.open = false,
    this.enabled = true,
  });

  final Widget child;
  final List<Widget> menuChildren;
  final String? tooltip;
  final bool open;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: menuChildren,
      builder: (context, controller, _) => VfQuietButton(
        tooltip: tooltip,
        open: open || controller.isOpen,
        onPressed: !enabled
            ? null
            : () => controller.isOpen ? controller.close() : controller.open(),
        child: child,
      ),
    );
  }
}

/// Hairline between groups of menu items.
class VfMenuDivider extends StatelessWidget {
  const VfMenuDivider({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: 5),
    child: Divider(height: 1, thickness: 1),
  );
}

/// Short, non-blocking messages at the bottom of the window. The shell has no
/// Scaffold, so messages are drawn here instead of in snack bars.
class VfToastHost extends StatefulWidget {
  const VfToastHost({super.key, required this.child, this.bottom = 44});

  final Widget child;
  final double bottom;

  /// Shows [message] in the enclosing host, or in a snack bar without one.
  static void show(BuildContext context, String message) {
    final host = context.getInheritedWidgetOfExactType<_VfToastScope>();
    if (host != null) {
      host.state._show(message);
      return;
    }
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  State<VfToastHost> createState() => _VfToastHostState();
}

class _VfToastScope extends InheritedWidget {
  const _VfToastScope({required this.state, required super.child});

  final _VfToastHostState state;

  @override
  bool updateShouldNotify(_VfToastScope oldWidget) => state != oldWidget.state;
}

class _VfToastHostState extends State<VfToastHost> {
  static const _hold = Duration(milliseconds: 2600);
  Timer? _timer;
  var _serial = 0;
  String? _message;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _show(String message) {
    _timer?.cancel();
    setState(() {
      _message = message;
      _serial++;
    });
    _timer = Timer(_hold, () {
      if (mounted) setState(() => _message = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final message = _message;
    return _VfToastScope(
      state: this,
      child: Stack(
        children: [
          widget.child,
          Positioned(
            left: 0,
            right: 0,
            bottom: widget.bottom,
            child: IgnorePointer(
              child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 160),
                  switchInCurve: Curves.easeOutCubic,
                  transitionBuilder: (child, animation) => FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 0.3),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  ),
                  child: message == null
                      ? const SizedBox.shrink()
                      : Material(
                          key: ValueKey(_serial),
                          color: c.isDark ? c.raised : c.inverse,
                          elevation: c.isDark ? 0 : 8,
                          shadowColor: Colors.black.withValues(alpha: 0.16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                            side: BorderSide(
                              color: c.isDark
                                  ? c.lineStrong
                                  : Colors.transparent,
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            child: Text(
                              message,
                              style: VfText.body(
                                c.isDark ? c.ink : c.onInverse,
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
