import 'package:flutter/material.dart';

// Fixture colours for tree-map data and tests. Not part of the UI palette.
const ink = Color(0xff19262e);
const teal = Color(0xff00696e);
const accent = Color(0xffd89853);
const line = Color(0xffd8e0e4);
const secondary = Color(0xff52636d);

/// Latin UI typeface. CJK and full-width punctuation fall through to [cjk].
const sans = 'Inter';
const cjk = 'Noto Sans SC';

/// Colours that follow the app theme instead of Material's tonal scheme.
///
/// Light and dark differ only in value; every role keeps the same meaning so a
/// widget reads the same way in both. Names are role names, not hue names.
class WorkspaceColors extends ThemeExtension<WorkspaceColors> {
  const WorkspaceColors({
    required this.isDark,
    required this.scheme,
    required this.chrome,
    required this.background,
    required this.surface,
    required this.raised,
    required this.sunken,
    required this.stripe,
    required this.line,
    required this.lineStrong,
    required this.ink,
    required this.secondary,
    required this.tertiary,
    required this.hover,
    required this.selection,
    required this.selectionStrong,
    required this.interactive,
    required this.onInteractive,
    required this.focus,
    required this.inverse,
    required this.onInverse,
    required this.success,
    required this.warning,
    required this.warningSurface,
    required this.danger,
    required this.dangerSurface,
    required this.info,
    required this.folder,
    required this.mapBar,
  });

  static const light = WorkspaceColors(
    isDark: false,
    scheme: ColorScheme(
      brightness: Brightness.light,
      primary: Color(0xff1a1a1e),
      onPrimary: Color(0xffffffff),
      primaryContainer: Color(0xffededf0),
      onPrimaryContainer: Color(0xff1a1a1e),
      secondary: Color(0xff63636b),
      onSecondary: Color(0xffffffff),
      secondaryContainer: Color(0xffededf0),
      onSecondaryContainer: Color(0xff2a2a30),
      tertiary: Color(0xff63636b),
      onTertiary: Color(0xffffffff),
      tertiaryContainer: Color(0xfffff1dc),
      onTertiaryContainer: Color(0xff7a4a0a),
      error: Color(0xffc42b1c),
      onError: Color(0xffffffff),
      errorContainer: Color(0xffffefec),
      onErrorContainer: Color(0xff8e1d12),
      surface: Color(0xffffffff),
      onSurface: Color(0xff1a1a1e),
      onSurfaceVariant: Color(0xff65656d),
      surfaceDim: Color(0xffe4e4e7),
      surfaceBright: Color(0xffffffff),
      surfaceContainerLowest: Color(0xffffffff),
      surfaceContainerLow: Color(0xfffcfcfc),
      surfaceContainer: Color(0xfff4f4f5),
      surfaceContainerHigh: Color(0xffededf0),
      surfaceContainerHighest: Color(0xffe6e6e8),
      outline: Color(0xffb9b9c0),
      outlineVariant: Color(0xffe6e6e6),
      shadow: Color(0x24000000),
      scrim: Color(0x66000000),
      inverseSurface: Color(0xff26262b),
      onInverseSurface: Color(0xffffffff),
      inversePrimary: Color(0xffffffff),
      surfaceTint: Colors.transparent,
    ),
    chrome: Color(0xfffafafa),
    background: Color(0xffffffff),
    surface: Color(0xffffffff),
    raised: Color(0xffffffff),
    sunken: Color(0xfff4f4f5),
    stripe: Color(0xfff7f7f8),
    line: Color(0xffe6e6e6),
    lineStrong: Color(0xffcfcfd4),
    ink: Color(0xff1a1a1e),
    secondary: Color(0xff65656d),
    tertiary: Color(0xff94949c),
    hover: Color(0x0a000000),
    selection: Color(0x10000000),
    selectionStrong: Color(0x1a000000),
    interactive: Color(0xff1a1a1e),
    onInteractive: Color(0xffffffff),
    focus: Color(0x8c1a1a1e),
    inverse: Color(0xff1f1f23),
    onInverse: Color(0xffffffff),
    success: Color(0xff1d824a),
    warning: Color(0xff8d5300),
    warningSurface: Color(0xfffff4e1),
    danger: Color(0xffc42b1c),
    dangerSurface: Color(0xffffefec),
    info: Color(0xff2f6fd6),
    folder: Color(0xff5b9bd5),
    mapBar: Color(0xff8ea8e3),
  );

  static const dark = WorkspaceColors(
    isDark: true,
    scheme: ColorScheme(
      brightness: Brightness.dark,
      primary: Color(0xffededf0),
      onPrimary: Color(0xff111113),
      primaryContainer: Color(0xff2a2a30),
      onPrimaryContainer: Color(0xffededf0),
      secondary: Color(0xff8e8e96),
      onSecondary: Color(0xff111113),
      secondaryContainer: Color(0xff26262b),
      onSecondaryContainer: Color(0xffc9c9cf),
      tertiary: Color(0xff8e8e96),
      onTertiary: Color(0xff111113),
      tertiaryContainer: Color(0xff2c2314),
      onTertiaryContainer: Color(0xfff0c27a),
      error: Color(0xfff0655a),
      onError: Color(0xff1a0c0a),
      errorContainer: Color(0xff2c1512),
      onErrorContainer: Color(0xfff5a29a),
      surface: Color(0xff111113),
      onSurface: Color(0xffededf0),
      onSurfaceVariant: Color(0xff8e8e96),
      surfaceDim: Color(0xff111113),
      surfaceBright: Color(0xff35353a),
      surfaceContainerLowest: Color(0xff0c0c0d),
      surfaceContainerLow: Color(0xff141416),
      surfaceContainer: Color(0xff1a1a1d),
      surfaceContainerHigh: Color(0xff1f1f23),
      surfaceContainerHighest: Color(0xff26262b),
      outline: Color(0xff45454c),
      outlineVariant: Color(0xff262629),
      shadow: Color(0x66000000),
      scrim: Color(0x99000000),
      inverseSurface: Color(0xffededf0),
      onInverseSurface: Color(0xff1f1f23),
      inversePrimary: Color(0xff1f1f23),
      surfaceTint: Colors.transparent,
    ),
    chrome: Color(0xff161618),
    background: Color(0xff111113),
    surface: Color(0xff18181b),
    raised: Color(0xff1c1c1f),
    sunken: Color(0xff1a1a1d),
    stripe: Color(0xff17171a),
    line: Color(0xff262629),
    lineStrong: Color(0xff3a3a41),
    ink: Color(0xffededf0),
    secondary: Color(0xff8e8e96),
    tertiary: Color(0xff5f5f67),
    hover: Color(0x0fffffff),
    selection: Color(0x14ffffff),
    selectionStrong: Color(0x1fffffff),
    interactive: Color(0xffededf0),
    onInteractive: Color(0xff111113),
    focus: Color(0x99ededf0),
    inverse: Color(0xffededf0),
    onInverse: Color(0xff1f1f23),
    success: Color(0xff4cc38a),
    warning: Color(0xfff0b350),
    warningSurface: Color(0xff291f10),
    danger: Color(0xfff0655a),
    dangerSurface: Color(0xff2a1512),
    info: Color(0xff7aa7f0),
    folder: Color(0xff7fb2ee),
    mapBar: Color(0xff7f9be0),
  );

  final bool isDark;

  /// Material scheme derived from the same values, for stock components.
  final ColorScheme scheme;

  /// Native title bar and navigation sidebar.
  final Color chrome;

  /// Main content area.
  final Color background;

  /// Cards and panels that sit on the content area.
  final Color surface;

  /// Menus, dialogs and popovers: one step above everything else.
  final Color raised;

  /// Text fields and other wells.
  final Color sunken;

  /// Table headers and quiet strips.
  final Color stripe;
  final Color line;
  final Color lineStrong;
  final Color ink;
  final Color secondary;
  final Color tertiary;

  /// Pointer and selection overlays, meant to be laid over a surface.
  final Color hover;
  final Color selection;
  final Color selectionStrong;

  /// The one "accent": ink itself. Used for primary actions and active marks.
  final Color interactive;
  final Color onInteractive;
  final Color focus;

  /// Toasts and tooltips.
  final Color inverse;
  final Color onInverse;

  final Color success;
  final Color warning;
  final Color warningSurface;
  final Color danger;
  final Color dangerSurface;
  final Color info;

  /// Folder glyphs only; every other file glyph stays neutral.
  final Color folder;

  /// First colour of the tree-map ramp.
  final Color mapBar;

  static WorkspaceColors of(BuildContext context) =>
      Theme.of(context).extension<WorkspaceColors>() ??
      (Theme.of(context).brightness == Brightness.dark ? dark : light);

  /// Legacy aliases kept for code written against the first palette.
  Color get teal => interactive;
  Color get rail => chrome;
  Color get rule => line;
  Color get bar => mapBar;
  Color get accent => warning;

  /// Blue-to-ink ramp for tree-map and bar charts. Darkest first.
  List<Color> get ramp => isDark
      ? const [
          Color(0xffa9c0f2),
          Color(0xff8aa7ea),
          Color(0xff6d8ede),
          Color(0xff5276cc),
          Color(0xff3d5fae),
          Color(0xff2f4a88),
          Color(0xff273765),
        ]
      : const [
          Color(0xffc9d8f6),
          Color(0xffa7bfee),
          Color(0xff839fe0),
          Color(0xff6080cf),
          Color(0xff4664b2),
          Color(0xff354c8c),
          Color(0xff273765),
        ];

  @override
  WorkspaceColors copyWith({
    bool? isDark,
    ColorScheme? scheme,
    Color? chrome,
    Color? background,
    Color? surface,
    Color? raised,
    Color? sunken,
    Color? stripe,
    Color? line,
    Color? lineStrong,
    Color? ink,
    Color? secondary,
    Color? tertiary,
    Color? hover,
    Color? selection,
    Color? selectionStrong,
    Color? interactive,
    Color? onInteractive,
    Color? focus,
    Color? inverse,
    Color? onInverse,
    Color? success,
    Color? warning,
    Color? warningSurface,
    Color? danger,
    Color? dangerSurface,
    Color? info,
    Color? folder,
    Color? mapBar,
  }) => WorkspaceColors(
    isDark: isDark ?? this.isDark,
    scheme: scheme ?? this.scheme,
    chrome: chrome ?? this.chrome,
    background: background ?? this.background,
    surface: surface ?? this.surface,
    raised: raised ?? this.raised,
    sunken: sunken ?? this.sunken,
    stripe: stripe ?? this.stripe,
    line: line ?? this.line,
    lineStrong: lineStrong ?? this.lineStrong,
    ink: ink ?? this.ink,
    secondary: secondary ?? this.secondary,
    tertiary: tertiary ?? this.tertiary,
    hover: hover ?? this.hover,
    selection: selection ?? this.selection,
    selectionStrong: selectionStrong ?? this.selectionStrong,
    interactive: interactive ?? this.interactive,
    onInteractive: onInteractive ?? this.onInteractive,
    focus: focus ?? this.focus,
    inverse: inverse ?? this.inverse,
    onInverse: onInverse ?? this.onInverse,
    success: success ?? this.success,
    warning: warning ?? this.warning,
    warningSurface: warningSurface ?? this.warningSurface,
    danger: danger ?? this.danger,
    dangerSurface: dangerSurface ?? this.dangerSurface,
    info: info ?? this.info,
    folder: folder ?? this.folder,
    mapBar: mapBar ?? this.mapBar,
  );

  @override
  WorkspaceColors lerp(ThemeExtension<WorkspaceColors>? other, double t) {
    if (other is! WorkspaceColors) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    ColorScheme mixScheme(ColorScheme a, ColorScheme b) {
      Color s(Color? x, Color? y) =>
          Color.lerp(x ?? Colors.transparent, y ?? Colors.transparent, t)!;
      return (t < 0.5 ? a : b).copyWith(
        primary: s(a.primary, b.primary),
        onPrimary: s(a.onPrimary, b.onPrimary),
        surface: s(a.surface, b.surface),
        onSurface: s(a.onSurface, b.onSurface),
        onSurfaceVariant: s(a.onSurfaceVariant, b.onSurfaceVariant),
      );
    }

    return WorkspaceColors(
      isDark: t < 0.5 ? isDark : other.isDark,
      scheme: mixScheme(scheme, other.scheme),
      chrome: mix(chrome, other.chrome),
      background: mix(background, other.background),
      surface: mix(surface, other.surface),
      raised: mix(raised, other.raised),
      sunken: mix(sunken, other.sunken),
      stripe: mix(stripe, other.stripe),
      line: mix(line, other.line),
      lineStrong: mix(lineStrong, other.lineStrong),
      ink: mix(ink, other.ink),
      secondary: mix(secondary, other.secondary),
      tertiary: mix(tertiary, other.tertiary),
      hover: mix(hover, other.hover),
      selection: mix(selection, other.selection),
      selectionStrong: mix(selectionStrong, other.selectionStrong),
      interactive: mix(interactive, other.interactive),
      onInteractive: mix(onInteractive, other.onInteractive),
      focus: mix(focus, other.focus),
      inverse: mix(inverse, other.inverse),
      onInverse: mix(onInverse, other.onInverse),
      success: mix(success, other.success),
      warning: mix(warning, other.warning),
      warningSurface: mix(warningSurface, other.warningSurface),
      danger: mix(danger, other.danger),
      dangerSurface: mix(dangerSurface, other.dangerSurface),
      info: mix(info, other.info),
      folder: mix(folder, other.folder),
      mapBar: mix(mapBar, other.mapBar),
    );
  }
}

List<FontVariation> _weightAxis(FontWeight weight) => [
  FontVariation.weight(weight.value.toDouble()),
];

/// Text on the shared UI typeface. The CJK fallback is a variable font, so a
/// weight has to travel on its `wght` axis as well as in [FontStyle.fontWeight].
TextStyle vfStyle(
  double size,
  FontWeight weight, {
  Color? color,
  double? height,
  double letterSpacing = 0,
}) => TextStyle(
  fontFamily: sans,
  fontFamilyFallback: const [cjk],
  fontSize: size,
  fontWeight: weight,
  color: color,
  height: height,
  letterSpacing: letterSpacing,
  fontFeatures: const [FontFeature.tabularFigures()],
  fontVariations: _weightAxis(weight),
);

/// Type scale: five sizes, three weights. Lines are tall enough for CJK.
abstract final class VfText {
  static TextStyle micro([Color? color]) =>
      vfStyle(11, FontWeight.w400, color: color, height: 1.4);

  static TextStyle caption([Color? color]) =>
      vfStyle(12, FontWeight.w400, color: color, height: 1.4);

  static TextStyle label([Color? color]) =>
      vfStyle(12, FontWeight.w500, color: color, height: 1.4);

  static TextStyle body([Color? color]) =>
      vfStyle(13, FontWeight.w400, color: color, height: 1.45);

  static TextStyle bodyMedium([Color? color]) =>
      vfStyle(13, FontWeight.w500, color: color, height: 1.45);

  static TextStyle bodyStrong([Color? color]) =>
      vfStyle(13, FontWeight.w600, color: color, height: 1.45);

  static TextStyle title([Color? color]) =>
      vfStyle(14, FontWeight.w600, color: color, height: 1.4);

  static TextStyle headline([Color? color]) => vfStyle(
    16,
    FontWeight.w600,
    color: color,
    height: 1.35,
    letterSpacing: -0.2,
  );

  static TextStyle stat([Color? color]) => vfStyle(
    24,
    FontWeight.w600,
    color: color,
    height: 1.2,
    letterSpacing: -0.5,
  );
}

const metricStyle = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);

TextTheme _textTheme(Color ink) => TextTheme(
  displayLarge: vfStyle(32, FontWeight.w600, height: 1.2, letterSpacing: -0.8),
  displayMedium: vfStyle(28, FontWeight.w600, height: 1.2, letterSpacing: -0.6),
  displaySmall: vfStyle(24, FontWeight.w600, height: 1.25, letterSpacing: -0.5),
  headlineLarge: vfStyle(
    24,
    FontWeight.w600,
    height: 1.25,
    letterSpacing: -0.5,
  ),
  headlineMedium: vfStyle(
    20,
    FontWeight.w600,
    height: 1.3,
    letterSpacing: -0.3,
  ),
  headlineSmall: vfStyle(
    17,
    FontWeight.w600,
    height: 1.35,
    letterSpacing: -0.2,
  ),
  titleLarge: vfStyle(16, FontWeight.w600, height: 1.35, letterSpacing: -0.2),
  titleMedium: vfStyle(14, FontWeight.w600, height: 1.4),
  titleSmall: vfStyle(13, FontWeight.w500, height: 1.45),
  bodyLarge: vfStyle(14, FontWeight.w400, height: 1.5),
  bodyMedium: vfStyle(13, FontWeight.w400, height: 1.45),
  bodySmall: vfStyle(12, FontWeight.w400, height: 1.4),
  labelLarge: vfStyle(13, FontWeight.w500, height: 1.2),
  labelMedium: vfStyle(12, FontWeight.w500, height: 1.2),
  labelSmall: vfStyle(11, FontWeight.w500, height: 1.2),
).apply(bodyColor: ink, displayColor: ink);

ThemeData viewFileTheme({bool dark = false}) {
  final c = dark ? WorkspaceColors.dark : WorkspaceColors.light;
  final scheme = c.scheme;
  final text = _textTheme(c.ink);
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    extensions: [c],
    scaffoldBackgroundColor: c.background,
    canvasColor: c.background,
    fontFamily: sans,
    fontFamilyFallback: const [cjk],
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    splashFactory: NoSplash.splashFactory,
    splashColor: Colors.transparent,
    highlightColor: c.hover,
    hoverColor: c.hover,
    focusColor: c.selectionStrong,
    dividerColor: c.line,
    iconTheme: IconThemeData(color: c.secondary, size: 16),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: c.interactive,
      selectionColor: c.selectionStrong,
      selectionHandleColor: c.interactive,
    ),
    dividerTheme: DividerThemeData(color: c.line, thickness: 1, space: 1),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: c.interactive,
      linearTrackColor: c.line,
      circularTrackColor: c.line,
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: const WidgetStatePropertyAll(8),
      radius: const Radius.circular(4),
      thumbVisibility: const WidgetStatePropertyAll(false),
      trackVisibility: const WidgetStatePropertyAll(false),
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => c.ink.withValues(
          alpha: states.contains(WidgetState.hovered) ? 0.36 : 0.2,
        ),
      ),
      crossAxisMargin: 2,
      mainAxisMargin: 2,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: c.raised,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: c.isDark
          ? Colors.black.withValues(alpha: 0.56)
          : const Color(0x26000000),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: c.line),
      ),
      menuPadding: const EdgeInsets.symmetric(vertical: 4),
      textStyle: VfText.body(c.ink),
    ),
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(c.raised),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(8),
        shadowColor: WidgetStatePropertyAll(
          c.isDark
              ? Colors.black.withValues(alpha: 0.56)
              : const Color(0x26000000),
        ),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(vertical: 4),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: c.line),
          ),
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.raised,
      surfaceTintColor: Colors.transparent,
      shadowColor: c.isDark
          ? Colors.black.withValues(alpha: 0.56)
          : const Color(0x33000000),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: c.line),
      ),
      titleTextStyle: VfText.headline(c.ink),
      contentTextStyle: VfText.body(c.secondary),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 500),
      decoration: BoxDecoration(
        color: c.inverse,
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: VfText.caption(c.onInverse),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: c.inverse,
      contentTextStyle: VfText.body(c.onInverse),
      elevation: 4,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      insetPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      actionTextColor: c.onInverse,
      disabledActionTextColor: c.onInverse.withValues(alpha: 0.38),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: Colors.transparent,
      selectedColor: c.selection,
      disabledColor: Colors.transparent,
      side: BorderSide(color: c.lineStrong),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      labelStyle: VfText.caption(c.ink),
      secondaryLabelStyle: VfText.caption(c.ink),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      labelPadding: const EdgeInsets.symmetric(horizontal: 2),
      showCheckmark: true,
      checkmarkColor: c.ink,
      iconTheme: IconThemeData(color: c.secondary, size: 14),
    ),
  );

  OutlineInputBorder fieldBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(8),
    borderSide: BorderSide(color: color),
  );

  return base.copyWith(
    textTheme: text,
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size.square(28)),
        fixedSize: const WidgetStatePropertyAll(Size.square(28)),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        iconSize: const WidgetStatePropertyAll(16),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.disabled) ? c.tertiary : c.secondary,
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? Colors.transparent
              : states.contains(WidgetState.hovered)
              ? c.hover
              : Colors.transparent,
        ),
        overlayColor: WidgetStatePropertyAll(c.selection),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: c.ink,
        disabledForegroundColor: c.tertiary,
        minimumSize: const Size(0, 30),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        textStyle: VfText.label(c.ink),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style:
          OutlinedButton.styleFrom(
            foregroundColor: c.ink,
            disabledForegroundColor: c.tertiary,
            minimumSize: const Size(0, 30),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            textStyle: VfText.label(c.ink),
            side: BorderSide(color: c.lineStrong),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ).copyWith(
            side: WidgetStateProperty.resolveWith(
              (states) => BorderSide(
                color: states.contains(WidgetState.disabled)
                    ? c.line
                    : c.lineStrong,
              ),
            ),
          ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.interactive,
        foregroundColor: c.onInteractive,
        minimumSize: const Size(0, 30),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        textStyle: VfText.label(c.onInteractive),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: c.sunken,
      labelStyle: VfText.caption(c.secondary),
      hintStyle: VfText.caption(c.tertiary),
      helperStyle: VfText.caption(c.tertiary),
      errorStyle: VfText.caption(c.danger),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      border: fieldBorder(Colors.transparent),
      enabledBorder: fieldBorder(Colors.transparent),
      focusedBorder: fieldBorder(c.ink),
      errorBorder: fieldBorder(c.danger),
      focusedErrorBorder: fieldBorder(c.danger),
    ),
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

/// 占比列的文字：父目录大小未知时写「—」，否则保留 1 位小数。
String shareLabel(double? ratio) => ratio == null ? '—' : percentLabel(ratio);

/// Keeps a long breadcrumb readable by scrolling towards its end.
class BreadcrumbStrip extends StatelessWidget {
  const BreadcrumbStrip({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: child,
    ),
  );
}

/// Centred explanation for an area that has nothing to show yet.
class BlankState extends StatelessWidget {
  const BlankState({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.action,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Widget? action;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Center(
      child: Padding(
        padding: EdgeInsets.all(compact ? 16 : 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: compact ? 36 : 44,
              height: compact ? 36 : 44,
              decoration: BoxDecoration(
                color: c.stripe,
                border: Border.all(color: c.line),
                borderRadius: BorderRadius.circular(compact ? 10 : 12),
              ),
              child: Icon(icon, size: compact ? 18 : 22, color: c.secondary),
            ),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: (compact
                  ? VfText.bodyStrong(c.ink)
                  : VfText.headline(c.ink)),
            ),
            if (detail != null) ...[
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: Text(
                  detail!,
                  textAlign: TextAlign.center,
                  style: VfText.body(c.secondary),
                ),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 18), action!],
          ],
        ),
      ),
    );
  }
}
