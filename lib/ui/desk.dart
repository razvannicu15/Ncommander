import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/i18n.dart';
import '../core/platform.dart';
import '../core/themes.dart';
import '../services/store.dart';

/// The desktop's look outside the panels: windows, dialogs, buttons and
/// fields, soft and rounded like the panel cards. On Android everything here falls back
/// to the usual Material widgets.

/// Corner radius: a bit tighter on the desktop.
double deskR(double mobile) => desktop ? math.min(mobile, 10) : mobile;

/// Light veil over the panels behind a window: they stay readable.
const deskBarrier = Color(0x470B1524);

/// Keeps a field with a button in it as low as the others.
BoxConstraints? get deskSuffix => desktop ? const BoxConstraints(minWidth: 32, minHeight: 26) : null;

TextStyle get titleText => TextStyle(fontSize: desktop ? 14.5 : 17);

ThemeData deskTheme(ThemeData base) {
  final cs = base.colorScheme;
  final d = DeskColors.of(cs, store.base);
  final light = cs.brightness == Brightness.light;
  final text = base.textTheme.bodyMedium!.copyWith(fontSize: 12.8, letterSpacing: 0, height: 1.3, fontWeight: FontWeight.w400, color: cs.onSurface,
      // Complete, like the localised Material styles, so both can animate into each other.
      inherit: false, textBaseline: TextBaseline.alphabetic, leadingDistribution: TextLeadingDistribution.even, decoration: TextDecoration.none);
  final face = light ? cs.surfaceContainerLowest : cs.surfaceContainerHigh;
  final edge = cs.outlineVariant;
  final strong = cs.primary;
  const round = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(8)));
  Color over(Color c) => Color.alphaBlend(d.hover, c);

  // The main button is filled with the accent, the others are quiet.
  ButtonStyle push(bool main) => ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(84, 32)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14, vertical: 4)),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        elevation: const WidgetStatePropertyAll(0),
        iconSize: const WidgetStatePropertyAll(16),
        shape: const WidgetStatePropertyAll(round),
        textStyle: WidgetStatePropertyAll(text.copyWith(fontWeight: FontWeight.w600)),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled) ? cs.onSurface.withValues(alpha: 0.38) : (main ? cs.onPrimary : cs.onSurface)),
        iconColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled) ? cs.onSurface.withValues(alpha: 0.38) : (main ? cs.onPrimary : cs.onSurfaceVariant)),
        backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled)
            ? cs.onSurface.withValues(alpha: 0.06)
            : s.contains(WidgetState.hovered) || s.contains(WidgetState.pressed)
                ? (main ? Color.alphaBlend(Colors.black.withValues(alpha: 0.12), cs.primary) : over(face))
                : (main ? cs.primary : face)),
        side: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled)
            ? BorderSide.none
            : s.contains(WidgetState.focused)
                ? BorderSide(color: main ? cs.onSurface : strong, width: 1.4)
                : main
                    ? BorderSide.none
                    : BorderSide(color: edge)),
      );

  OutlineInputBorder field(Color c, [double w = 1]) =>
      OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: c, width: w));

  return base.copyWith(
    dialogTheme: base.dialogTheme.copyWith(barrierColor: deskBarrier),
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    textTheme: base.textTheme.copyWith(
      bodyLarge: text,
      bodyMedium: text,
      bodySmall: text.copyWith(fontSize: 12),
      titleLarge: text.copyWith(fontSize: 14, fontWeight: FontWeight.w600),
      titleMedium: text.copyWith(fontSize: 13.5, fontWeight: FontWeight.w600),
      titleSmall: text.copyWith(fontWeight: FontWeight.w600),
      labelLarge: text.copyWith(fontWeight: FontWeight.w500),
    ),
    appBarTheme: base.appBarTheme.copyWith(backgroundColor: d.bar, toolbarHeight: 40, scrolledUnderElevation: 0),
    filledButtonTheme: FilledButtonThemeData(style: push(true)),
    textButtonTheme: TextButtonThemeData(style: push(false)),
    outlinedButtonTheme: OutlinedButtonThemeData(style: push(false)),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(30, 30)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(5)),
        iconSize: const WidgetStatePropertyAll(18),
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const WidgetStatePropertyAll(round),
        backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? d.hot : s.contains(WidgetState.hovered) ? d.hover : Colors.transparent),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const WidgetStatePropertyAll(round),
        side: WidgetStatePropertyAll(BorderSide(color: edge)),
        iconSize: const WidgetStatePropertyAll(16),
        textStyle: WidgetStatePropertyAll(text.copyWith(fontWeight: FontWeight.w500)),
        foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled) ? cs.onSurface.withValues(alpha: 0.4) : cs.onSurface),
        backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? d.hot : face),
      ),
    ),
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(light ? cs.surfaceContainerLowest : cs.surfaceContainer),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(8),
        shadowColor: const WidgetStatePropertyAll(Color(0x66000000)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
        side: WidgetStatePropertyAll(BorderSide(color: edge)),
        shape: const WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(12)))),
      ),
    ),
    // Everything is set here: menu items otherwise borrow the text buttons' look.
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        textStyle: WidgetStatePropertyAll(text),
        elevation: const WidgetStatePropertyAll(0),
        side: const WidgetStatePropertyAll(BorderSide.none),
        shape: const WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(7)))),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled) ? cs.onSurface.withValues(alpha: 0.38) : cs.onSurface),
        iconColor: WidgetStatePropertyAll(cs.primary),
        backgroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.hovered) || s.contains(WidgetState.focused) || s.contains(WidgetState.pressed) ? d.hot : Colors.transparent),
      ),
    ),
    dividerTheme: DividerThemeData(color: edge),
    checkboxTheme: CheckboxThemeData(
      visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(4))),
      side: BorderSide(color: cs.onSurfaceVariant.withValues(alpha: 0.7), width: 1.2),
    ),
    chipTheme: base.chipTheme.copyWith(
      shape: round,
      side: BorderSide(color: edge),
      backgroundColor: face,
      selectedColor: d.hot,
      labelStyle: text,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: cs.surfaceContainerLowest,
      hoverColor: Colors.transparent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 11),
      border: field(edge),
      enabledBorder: field(edge),
      focusedBorder: field(strong, 1.6),
      errorBorder: field(cs.error),
      focusedErrorBorder: field(cs.error, 1.6),
      hintStyle: text.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
    ),
    listTileTheme: ListTileThemeData(
      dense: true,
      visualDensity: const VisualDensity(vertical: -3),
      minVerticalPadding: 5,
      minLeadingWidth: 20,
      horizontalTitleGap: 11,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10),
      titleTextStyle: text,
      subtitleTextStyle: text.copyWith(fontSize: 12, color: cs.onSurfaceVariant),
      selectedColor: cs.onSurface,
      selectedTileColor: d.hot,
      shape: round,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: light ? cs.surfaceContainerLowest : cs.surfaceContainer,
      elevation: 8,
      shadowColor: const Color(0x66000000),
      textStyle: text,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: edge)),
    ),
    drawerTheme: const DrawerThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.horizontal(right: Radius.circular(14))), width: 290, scrimColor: deskBarrier),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 400),
      textStyle: text.copyWith(fontSize: 12, color: cs.onInverseSurface),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(color: cs.inverseSurface, borderRadius: BorderRadius.circular(7)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      width: 460,
      shape: round,
      contentTextStyle: text.copyWith(color: cs.onInverseSurface),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: strong),
    sliderTheme: base.sliderTheme.copyWith(trackHeight: 3, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7)),
  );
}

/// Caption of a window: name on the left, × on the right.
class DeskTitleBar extends StatelessWidget {
  const DeskTitleBar({super.key, required this.title, this.actions = const [], this.closable = true, this.background, this.foreground, this.height = 46});
  final Widget title;
  final List<Widget> actions;
  final bool closable;
  final Color? background, foreground;
  final double height;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = foreground ?? cs.onSurface;
    return Container(
      constraints: BoxConstraints(minHeight: height),
      color: background,
      child: Row(children: [
        const SizedBox(width: 18),
        Expanded(
          child: DefaultTextStyle.merge(
            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: fg),
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: title),
          ),
        ),
        IconTheme.merge(data: IconThemeData(color: fg, size: 17), child: Row(mainAxisSize: MainAxisSize.min, children: actions)),
        if (closable)
          Padding(
            padding: const EdgeInsets.only(left: 6, right: 8),
            child: IconButton(
              tooltip: tr('Închide (Esc)', 'Close (Esc)'),
              onPressed: () => Navigator.of(context).maybePop(),
              icon: Icon(Icons.close_rounded, size: 17, color: foreground ?? cs.onSurfaceVariant),
            ),
          ),
      ]),
    );
  }
}

/// Around a page shown inside the viewer: its bar goes away, its buttons move
/// to the viewer's toolbar and what it learns about the file to the details.
class ViewerHost extends InheritedWidget {
  const ViewerHost({super.key, required this.actions, required this.facts, this.quiet = false, this.onEdit, required super.child});
  final ValueNotifier<List<Widget>> actions;
  final ValueNotifier<Map<String, String>> facts;

  /// A preview beside the files: no sound, no slow converters.
  final bool quiet;

  /// Opens the editor properly (files from archives and servers go back there).
  final VoidCallback? onEdit;

  void addFacts(Map<String, String> m) => facts.value = {...facts.value, ...m};

  static ViewerHost? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<ViewerHost>();

  @override
  bool updateShouldNotify(ViewerHost old) => false;
}

/// App bar of a page; on the desktop a slim window caption.
class PageBar extends StatelessWidget implements PreferredSizeWidget {
  const PageBar({super.key, required this.title, this.actions = const [], this.bottom, this.titleSpacing, this.toolbarHeight, this.backgroundColor, this.foregroundColor});
  final Widget title;
  final List<Widget> actions;
  final PreferredSizeWidget? bottom;
  final double? titleSpacing, toolbarHeight;
  final Color? backgroundColor, foregroundColor;

  static const _h = 46.0;

  @override
  Size get preferredSize => Size.fromHeight((desktop ? _h : toolbarHeight ?? kToolbarHeight) + (bottom?.preferredSize.height ?? 0));

  @override
  Widget build(BuildContext context) {
    final host = ViewerHost.maybeOf(context);
    if (host != null) {
      if (!host.quiet) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) host.actions.value = actions;
        });
      }
      return SizedBox(height: bottom?.preferredSize.height ?? 0, child: bottom);
    }
    return desktop
      ? Column(children: [
          SizedBox(
            height: _h,
            child: DeskTitleBar(title: title, actions: actions, background: backgroundColor, foreground: foregroundColor, height: _h),
          ),
          if (bottom != null) SizedBox(height: bottom!.preferredSize.height, child: bottom),
        ])
      : AppBar(
          title: title,
          actions: actions,
          bottom: bottom,
          titleSpacing: titleSpacing,
          toolbarHeight: toolbarHeight,
          backgroundColor: backgroundColor,
          foregroundColor: foregroundColor,
        );
  }
}

/// File name and details: two lines on a phone, one in a window caption.
Widget nameAndDetails(Widget name, Widget? details) => desktop
    ? Row(children: [Flexible(child: name), if (details != null) ...[const SizedBox(width: 12), details]])
    : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [name, if (details != null) details]);

Color _windowColor(ColorScheme cs) => cs.brightness == Brightness.light ? cs.surfaceContainerLow : cs.surfaceContainer;

BoxDecoration _windowBox(ColorScheme cs) => BoxDecoration(
      color: _windowColor(cs),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: cs.outlineVariant),
      boxShadow: const [BoxShadow(color: Color(0x3D0B1524), blurRadius: 44, offset: Offset(0, 16)), BoxShadow(color: Color(0x1F0B1524), blurRadius: 6, offset: Offset(0, 1))],
    );

/// AlertDialog; on the desktop a small window with a caption.
class AppDialog extends StatelessWidget {
  const AppDialog({
    super.key,
    this.icon,
    this.title,
    this.content,
    this.actions = const [],
    this.scrollable = false,
    this.contentPadding,
    this.actionsAlignment,
    this.actionsOverflowButtonSpacing,
    this.closable = true,
  });
  final Widget? icon, title, content;
  final List<Widget> actions;
  final bool scrollable;
  final EdgeInsetsGeometry? contentPadding;
  final MainAxisAlignment? actionsAlignment;
  final double? actionsOverflowButtonSpacing;

  /// False while something runs behind it that closes the dialog itself.
  final bool closable;

  @override
  Widget build(BuildContext context) {
    if (!desktop) {
      return AlertDialog(
        icon: icon,
        title: title,
        // Large phone text: the title doesn't need to grow as much.
        titleTextStyle: MediaQuery.textScalerOf(context).scale(10) > 11.6 ? Theme.of(context).textTheme.titleLarge : null,
        content: content,
        actions: actions.isEmpty ? null : actions,
        scrollable: scrollable,
        contentPadding: contentPadding,
        actionsAlignment: actionsAlignment,
        actionsOverflowButtonSpacing: actionsOverflowButtonSpacing,
      );
    }
    final cs = Theme.of(context).colorScheme;
    Widget body = Padding(padding: const EdgeInsets.fromLTRB(18, 6, 18, 8), child: content);
    if (scrollable) body = SingleChildScrollView(child: body);
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(),
      insetPadding: const EdgeInsets.all(30),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 400, maxWidth: 560),
        child: IntrinsicWidth(
          child: DecoratedBox(
            decoration: _windowBox(cs),
            child: Padding(
              padding: const EdgeInsets.all(1),
              child: Material(
                type: MaterialType.transparency,
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  DeskTitleBar(title: title ?? const Text('Ncommander'), closable: closable),
                  if (content != null) Flexible(child: body),
                  if (actions.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
                      child: Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 6, children: actions),
                    )
                  else
                    const SizedBox(height: 10),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Bottom sheet; on the desktop the same content in a small window.
Future<T?> showSheet<T>({required BuildContext context, required WidgetBuilder builder, bool isScrollControlled = false}) {
  if (!desktop) return showModalBottomSheet<T>(context: context, isScrollControlled: isScrollControlled, builder: builder);
  return showDialog<T>(
    context: context,
    builder: (ctx) => Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(),
      insetPadding: const EdgeInsets.all(30),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: DecoratedBox(
          decoration: _windowBox(Theme.of(ctx).colorScheme),
          child: Padding(
            padding: const EdgeInsets.all(1),
            child: ClipRRect(borderRadius: BorderRadius.circular(13), child: Material(type: MaterialType.transparency, child: SingleChildScrollView(child: builder(ctx)))),
          ),
        ),
      ),
    ),
  );
}

/// Opens a page. On the desktop, with [window], it floats over the panels in
/// a window of that size; without, it fills the app (viewers, editor).
Route<T> pageRoute<T>({required WidgetBuilder builder, Size? window}) {
  if (!desktop) return MaterialPageRoute<T>(builder: builder);
  return PageRouteBuilder<T>(
    opaque: window == null,
    barrierColor: window == null ? null : deskBarrier,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (context, _, __) {
      if (window == null) return builder(context);
      return LayoutBuilder(builder: (context, box) {
        final size = Size(math.min(window.width, box.maxWidth - 32), math.min(window.height, box.maxHeight - 32));
        return Center(
          child: Container(
            width: size.width,
            height: size.height,
            padding: const EdgeInsets.all(1),
            decoration: _windowBox(Theme.of(context).colorScheme),
            // The page lays itself out for its window, not for the whole app.
            child: ClipRRect(
              borderRadius: BorderRadius.circular(13),
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(size: size),
                child: Theme(
                  data: Theme.of(context).copyWith(scaffoldBackgroundColor: _windowColor(Theme.of(context).colorScheme)),
                  child: Builder(builder: builder),
                ),
              ),
            ),
          ),
        );
      });
    },
  );
}

/// On / off: a switch, smaller on the desktop.
class ToggleTile extends StatelessWidget {
  const ToggleTile({super.key, this.icon, required this.title, this.subtitle, required this.value, required this.onChanged, this.contentPadding});
  final IconData? icon;
  final Widget title;
  final Widget? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final EdgeInsetsGeometry? contentPadding;

  @override
  Widget build(BuildContext context) => desktop
      ? ListTile(
          leading: icon == null ? null : Icon(icon, size: 18),
          contentPadding: contentPadding,
          title: title,
          subtitle: subtitle,
          onTap: () => onChanged(!value),
          trailing: SizedBox(width: 40, height: 24, child: FittedBox(child: Switch(value: value, onChanged: onChanged))),
        )
      : SwitchListTile(
          secondary: icon == null ? null : Icon(icon),
          contentPadding: contentPadding,
          title: title,
          subtitle: subtitle,
          value: value,
          onChanged: onChanged,
        );
}
