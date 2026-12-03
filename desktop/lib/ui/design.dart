import 'package:flutter/material.dart';

// Shared accents used in tree-map data and test fixtures.
const ink = Color(0xff19262e);
const teal = Color(0xff00696e);
const accent = Color(0xffd89853);
const line = Color(0xffd8e0e4);
const secondary = Color(0xff52636d);

class WorkspaceColors {
  const WorkspaceColors(this.scheme);

  final ColorScheme scheme;

  bool get dark => scheme.brightness == Brightness.dark;
  Color get ink => scheme.onSurface;
  Color get teal => scheme.primary;
  Color get accent => scheme.tertiary;
  Color get background => scheme.surface;
  Color get surface => scheme.surfaceContainerLowest;
  Color get raised => scheme.surfaceContainerHigh;
  Color get rail => scheme.surfaceContainer;
  Color get stripe => scheme.surfaceContainerLow;
  Color get line => scheme.outlineVariant;
  Color get rule => dark ? const Color(0xff2b2e38) : const Color(0xffe6e9ef);
  Color get hover => dark ? const Color(0xff242731) : const Color(0xffeef1f7);
  Color get secondary => scheme.onSurfaceVariant;
  Color get selection => scheme.secondaryContainer;
  Color get warning => scheme.onTertiaryContainer;
  Color get warningSurface => scheme.tertiaryContainer;
  Color get danger => scheme.error;
  Color get success => dark ? const Color(0xffabdcae) : const Color(0xff28683d);
  Color get bar => scheme.secondary;

  static WorkspaceColors of(BuildContext context) =>
      WorkspaceColors(Theme.of(context).colorScheme);
}

const metricStyle = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);
const _controlTextStyle = TextStyle(
  fontFamily: 'Segoe UI',
  fontFamilyFallback: ['Microsoft YaHei', 'Arial'],
  fontSize: 12,
);

ThemeData viewFileTheme({bool dark = false}) {
  final scheme =
      ColorScheme.fromSeed(
        seedColor: const Color(0xff6379c9),
        brightness: dark ? Brightness.dark : Brightness.light,
      ).copyWith(
        primary: dark ? const Color(0xffb9c7ff) : const Color(0xff394f99),
        onPrimary: dark ? const Color(0xff1b2442) : Colors.white,
        secondaryContainer: dark
            ? const Color(0xff2a314a)
            : const Color(0xffe6ecfc),
        onSecondaryContainer: dark
            ? const Color(0xffc6d1ff)
            : const Color(0xff2e468c),
        surface: dark ? const Color(0xff1a1c22) : const Color(0xfffafbfc),
        surfaceContainerLowest: dark ? const Color(0xff1a1c22) : Colors.white,
        surfaceContainerLow: dark
            ? const Color(0xff20232a)
            : const Color(0xfff4f6f9),
        surfaceContainer: dark
            ? const Color(0xff13151a)
            : const Color(0xfff0f2f6),
        surfaceContainerHigh: dark ? const Color(0xff1e2128) : Colors.white,
        onSurface: dark ? const Color(0xfff0f2f7) : const Color(0xff202536),
        onSurfaceVariant: dark
            ? const Color(0xffa8afbe)
            : const Color(0xff555e71),
        outline: dark ? const Color(0xff424755) : const Color(0xffb6becc),
        outlineVariant: dark
            ? const Color(0xff333743)
            : const Color(0xffd7dce6),
        tertiaryContainer: dark
            ? const Color(0xff3f3323)
            : const Color(0xffffeccb),
        onTertiaryContainer: dark
            ? const Color(0xffffd996)
            : const Color(0xff69411b),
        surfaceTint: Colors.transparent,
      );
  final p = WorkspaceColors(scheme);
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: p.background,
    fontFamily: _controlTextStyle.fontFamily,
    fontFamilyFallback: _controlTextStyle.fontFamilyFallback,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    dividerColor: p.line,
    hoverColor: p.hover,
    focusColor: p.teal.withValues(alpha: .12),
    iconTheme: IconThemeData(color: p.secondary, size: 18),
    appBarTheme: AppBarThemeData(
      backgroundColor: scheme.surface,
      foregroundColor: scheme.onSurface,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    searchBarTheme: SearchBarThemeData(
      backgroundColor: WidgetStatePropertyAll(p.raised),
      elevation: const WidgetStatePropertyAll(0),
      shape: const WidgetStatePropertyAll(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(7)),
        ),
      ),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 11),
      ),
      constraints: const BoxConstraints(minHeight: 38, maxHeight: 38),
      textStyle: WidgetStatePropertyAll(
        _controlTextStyle.copyWith(color: p.ink, fontSize: 13),
      ),
      hintStyle: WidgetStatePropertyAll(
        _controlTextStyle.copyWith(color: p.secondary, fontSize: 13),
      ),
      side: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.focused)
            ? BorderSide(color: scheme.primary, width: 2)
            : BorderSide(color: p.line),
      ),
    ),
    cardTheme: CardThemeData(
      color: p.surface,
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.raised,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: p.line),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.raised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(7)),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: p.ink,
        borderRadius: BorderRadius.circular(4),
      ),
      textStyle: _controlTextStyle.copyWith(color: p.surface, fontSize: 11),
      waitDuration: const Duration(milliseconds: 380),
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: p.ink, displayColor: p.ink),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      labelStyle: TextStyle(color: p.secondary, fontSize: 12),
      hintStyle: TextStyle(color: p.secondary, fontSize: 12),
      contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: p.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: p.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: scheme.primary, width: 2),
      ),
      filled: true,
      fillColor: p.raised,
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        minimumSize: const Size(0, 36),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        textStyle: _controlTextStyle,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        minimumSize: const Size(0, 36),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        side: BorderSide(color: p.line),
        textStyle: _controlTextStyle,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        minimumSize: const Size(0, 36),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        textStyle: _controlTextStyle,
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(2)),
    ),
    chipTheme: base.chipTheme.copyWith(labelStyle: _controlTextStyle),
  );
}

String bytesLabel(int bytes) {
  final magnitude = bytes.abs();
  final sign = bytes < 0 ? '−' : '';
  if (magnitude < 1024) return '$sign$magnitude B';
  const units = ['KB', 'MB', 'GB', 'TB', 'PB', 'EB'];
  var value = magnitude / 1024;
  var i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return '$sign${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[i]}';
}

String countLabel(int value) => value.toString().replaceAllMapped(
  RegExp(r'\B(?=(\d{3})+(?!\d))'),
  (_) => ',',
);

String timeLabel(DateTime value) {
  final t = value.toLocal();
  String pad(int value) => value.toString().padLeft(2, '0');
  return '${t.year}-${pad(t.month)}-${pad(t.day)} ${pad(t.hour)}:${pad(t.minute)}';
}

String percentLabel(double ratio) => '${(ratio * 100).toStringAsFixed(1)}%';

class BreadcrumbStrip extends StatelessWidget {
  const BreadcrumbStrip({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: child,
    ),
  );
}

class BlankState extends StatelessWidget {
  const BlankState({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = WorkspaceColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(19),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 27, color: p.teal),
            const SizedBox(height: 9),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            if (detail != null) ...[
              const SizedBox(height: 5),
              Text(
                detail!,
                textAlign: TextAlign.center,
                style: TextStyle(color: p.secondary, fontSize: 12),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 12), action!],
          ],
        ),
      ),
    );
  }
}
