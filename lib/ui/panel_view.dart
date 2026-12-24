import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:pdfrx/pdfrx.dart';

import '../core/file_types.dart';
import '../core/format.dart';
import '../core/i18n.dart';
import '../core/platform.dart';
import '../core/themes.dart';
import '../models/entry.dart';
import '../models/panel.dart';
import '../services/fs.dart';
import '../services/native.dart';
import '../services/office.dart';
import '../services/store.dart';
import 'connections.dart';
import 'widgets.dart';
import '../services/picture.dart';
import 'viewer.dart';

enum PanelAction {
  newTab,
  closeTab,
  filter,
  sort,
  hidden,
  selectMask,
  selectAll,
  invert,
  search,
  bookmark,
  copyPath,
  refresh,
  dirSizes,
  sameAsOther,
}

/// Fixed height of a compact (single-line) row; detailed rows size themselves.
double rowHeight(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale((desktop ? (store.compact ? 24.0 : 28.0) : (store.compact ? 38.0 : 44.0)) * store.fontScale);

/// Sizes and dates in the compact table; the desktop uses the name's size, as TC.
double get _numSize => (desktop ? 12.4 : 12.5) * store.fontScale;

TextStyle _titleStyle(BuildContext context, double size) =>
    DefaultTextStyle.of(context).style.copyWith(fontSize: size, height: 1.15, letterSpacing: 0, fontWeight: FontWeight.w700);

/// Text size (phone text size included) and lines for a panel's title.
(double, int) _fitTitle(BuildContext context, String t, double width) {
  final full = MediaQuery.textScalerOf(context).scale(16 * fz);
  bool fits(double size, int lines) {
    final tp = TextPainter(text: TextSpan(text: t, style: _titleStyle(context, size)), textDirection: TextDirection.ltr, maxLines: lines)
      ..layout(maxWidth: math.max(0, width));
    return !tp.didExceedMaxLines;
  }

  for (var s = full; s >= full * 0.8; s -= 0.5) {
    if (fits(s, 1)) return (s, 1);
  }
  // Two lines have to fit the header's height.
  final two = math.min(full * 0.8, desktop ? 14.0 : 17.0);
  for (var s = two; s > 11; s -= 0.5) {
    if (fits(s, 2)) return (s, 2);
  }
  return (math.min(two, 11), 2);
}

double _textW(BuildContext context, String t, double size) {
  final tp = TextPainter(
    text: TextSpan(text: t, style: TextStyle(fontSize: size, fontFeatures: const [FontFeature.tabularFigures()])),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  return tp.width;
}

/// Compact view columns, measured with the phone's text size so "38,1 KB"
/// never gets cut. The date drops out when the panel is too narrow.
(double, double) tableCols(BuildContext context, double width) {
  final f = _numSize;
  final sizeW = _textW(context, desktop ? '1023,99 M' : '999,9 MB', f) + (desktop ? 20 : 12);
  final dateW = _textW(context, desktop ? '22.11.2026 14:05' : '22.11.2026', f) + 14;
  final icon = (desktop ? 24 : 24) + 24 * store.fontScale * dz;
  return (sizeW, width - icon - sizeW - dateW - 12 >= 110 ? dateW : 0);
}

/// Desktop date column, always complete: "23.11.2026 06:31".
String fmtDeskDate(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}.${two(d.month)}.${d.year} ${two(d.hour)}:${two(d.minute)}';
}

/// Separate "Ext" column like Total Commander (desktop, wide enough panels).
double extCol(BuildContext context, double width) =>
    desktop && width >= 420 ? _textW(context, 'xlsx', _numSize) + 22 : 0;

const _monthsRo = ['ian.', 'feb.', 'mar.', 'apr.', 'mai', 'iun.', 'iul.', 'aug.', 'sept.', 'oct.', 'nov.', 'dec.'];
const _monthsEn = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "22 nov. 2026, 14:05" — the detailed rows have room for it.
String fmtLongDate(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  final m = (isEn ? _monthsEn : _monthsRo)[d.month - 1];
  return '${d.day} $m ${d.year}, ${two(d.hour)}:${two(d.minute)}';
}

class PanelView extends StatefulWidget {
  const PanelView({
    super.key,
    required this.panel,
    required this.active,
    required this.onActivate,
    required this.onOpen,
    required this.onDrawer,
    required this.onAction,
    this.onContext,
  });

  final Panel panel;
  final bool active;
  final VoidCallback onActivate;
  final void Function(Entry) onOpen;
  final VoidCallback onDrawer;
  final void Function(PanelAction) onAction;

  /// Right click on the desktop: context menu at this screen position.
  final void Function(Offset)? onContext;

  @override
  State<PanelView> createState() => _PanelViewState();
}

class _PanelViewState extends State<PanelView> {
  final _scroll = ScrollController();
  final _crumbs = ScrollController();
  final _filter = TextEditingController();
  int _seenTick = -1;
  final _focusKey = GlobalKey();
  String? _flash;

  Panel get p => widget.panel;

  @override
  void initState() {
    super.initState();
    p.addListener(_onPanel);
  }

  @override
  void didUpdateWidget(PanelView old) {
    super.didUpdateWidget(old);
    if (old.panel != widget.panel) {
      old.panel.removeListener(_onPanel);
      widget.panel.addListener(_onPanel);
    }
  }

  @override
  void dispose() {
    p.removeListener(_onPanel);
    _scroll.dispose();
    _crumbs.dispose();
    _filter.dispose();
    super.dispose();
  }

  void _onPanel() {
    if (!mounted) return;
    setState(() {});
    if (_seenCursor != p.cursorTick) {
      _seenCursor = p.cursorTick;
      if (_showCursor) WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCursor());
    }
    if (!p.loading && _seenTick != p.focusTick) {
      _seenTick = p.focusTick;
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToFocus());
    }
    if (_filter.text != p.filter) _filter.text = p.filter;
  }

  void _scrollToFocus() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_crumbs.hasClients) _crumbs.jumpTo(_crumbs.position.maxScrollExtent);
    });
    if (!_scroll.hasClients) return;
    final name = p.focusName;
    if (name == null) {
      _scroll.jumpTo(0);
      return;
    }
    final i = p.entries.indexWhere((e) => e.name == name);
    if (i < 0) {
      _scroll.jumpTo(0);
      return;
    }
    // Detailed rows vary in height: jump near it, then centre it exactly.
    final h = p.table ? rowHeight(context) : MediaQuery.textScalerOf(context).scale(68 * store.fontScale * dz);
    final idx = i + (_showParent ? 1 : 0);
    final view = _scroll.position.viewportDimension;
    final target = (idx * h - view / 2 + h / 2).clamp(0.0, _scroll.position.maxScrollExtent);
    _scroll.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = _focusKey.currentContext;
      if (c != null && c.mounted) Scrollable.ensureVisible(c, alignment: 0.5);
    });
    setState(() => _flash = name);
    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted && _flash == name) setState(() => _flash = null);
    });
  }

  int _seenCursor = 0;
  final _cursorKey = GlobalKey();

  // Separate key for grid tiles: sharing one would hand a tile's animation
  // state (rounded border) to a list row when the view changes.
  final _gridKey = GlobalKey();

  /// The cursor shows on the active panel once a keyboard is in use (always on Windows).
  bool get _showCursor => widget.active && keyboardUsed.value;

  /// Keeps the cursor row on screen, scrolling as little as possible.
  void _scrollToCursor() {
    if (!mounted || !_scroll.hasClients) return;
    final c = (p.grid ? _gridKey : _cursorKey).currentContext;
    if (c != null && c.mounted) {
      Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
      Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
      return;
    }
    // Row not built yet (Page Down, End): jump near it, then settle.
    final i = p.entries.indexWhere((e) => e.name == p.cursor);
    if (i < 0) return;
    final grid = p.grid;
    final h = grid
        ? (_width / p.gridCols) / 0.8
        : p.table
            ? rowHeight(context)
            : MediaQuery.textScalerOf(context).scale(68 * store.fontScale * dz);
    final idx = (i + (_showParent ? 1 : 0)) ~/ (grid ? p.gridCols : 1);
    final view = _scroll.position.viewportDimension;
    _scroll.jumpTo((idx * h - view / 2).clamp(0.0, _scroll.position.maxScrollExtent));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c2 = (p.grid ? _gridKey : _cursorKey).currentContext;
      if (c2 != null && c2.mounted) Scrollable.ensureVisible(c2, alignment: 0.5);
    });
  }

  String? _lastClick;
  DateTime _lastClickAt = DateTime(0);

  /// On the desktop a click only moves the cursor; a double click opens.
  bool _double(String name) {
    if (!desktop) return true;
    final now = DateTime.now();
    final d = _lastClick == name && now.difference(_lastClickAt) < const Duration(milliseconds: 450);
    _lastClick = d ? null : name;
    _lastClickAt = now;
    return d;
  }

  /// Touch: tap opens (or toggles while selecting). Mouse: click = cursor,
  /// double click = open, Ctrl+click = select, Shift+click = select a range.
  void _click(Entry e, bool selecting) {
    widget.onActivate();
    if (!desktop) {
      p.setCursor(e.name, notify: false);
      if (selecting) {
        p.toggle(e);
      } else {
        widget.onOpen(e);
      }
      return;
    }
    final kb = HardwareKeyboard.instance;
    if (kb.isControlPressed) {
      p.toggle(e);
      p.setCursor(e.name);
      return;
    }
    if (kb.isShiftPressed) {
      p.selectSpan(e);
      p.setCursor(e.name);
      return;
    }
    final open = _double(e.name);
    p.setCursor(e.name);
    if (open) widget.onOpen(e);
  }

  /// Server rows in the FTP / cloud list have no size or date.
  bool _noMeta(Entry e) => e.modified.millisecondsSinceEpoch == 0 && isNetList(p.path);

  /// Right click: the row joins (or becomes) the selection, then the menu.
  void _menu2(Entry e, Offset at) {
    widget.onActivate();
    if (!p.selected.contains(e.path)) {
      p.clearSelection();
      p.toggle(e);
    }
    p.setCursor(e.name);
    widget.onContext?.call(at);
  }

  void _press(Entry e, bool selecting, bool sel) {
    widget.onActivate();
    HapticFeedback.selectionClick();
    // Long press toggles just this row (ranges: Shift+click / Shift+arrows).
    p.toggle(e);
  }

  bool get _showParent => store.showParent && !p.atRoot && !p.atVolumeRoot && p.filter.isEmpty;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // Desktop: the drives stand on the window, the panel is a card under them.
    Widget card(Widget child) => !desktop
        ? ColoredBox(color: cs.surface, child: child)
        : Column(children: [
            if (store.driveBar) _driveBar(cs) else const SizedBox(height: 2),
            Expanded(
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(color: _d(cs).list, borderRadius: BorderRadius.circular(12)),
                foregroundDecoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  // Barely there: the coloured path line already tells which one is active.
                  border: Border.all(color: widget.active ? cs.primary.withValues(alpha: 0.2) : cs.outlineVariant.withValues(alpha: 0.5)),
                ),
                child: child,
              ),
            ),
          ]);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (!widget.active) widget.onActivate();
      },
      child: card(
        Column(children: [
          if (desktop) _pathLine(cs) else _header(cs),
          if (p.filtering) _filterBar(cs),
          // The inactive panel steps back a little.
          Expanded(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              // A wash of the background is cheaper than an opacity layer while scrolling.
              foregroundDecoration: BoxDecoration(color: cs.surface.withValues(alpha: widget.active || desktop ? 0 : 0.3)),
              child: LayoutBuilder(builder: (_, c) {
                _width = c.maxWidth;
                return _list(cs);
              }),
            ),
          ),
          if (desktop) _statusLine(cs),
        ]),
      ),
    );
  }

  DeskColors _d(ColorScheme cs) => DeskColors.of(cs, store.base);
  String _size(int v) => desktop ? fmtSizeTc(v) : fmtSize(v);

  // ---------------------------------------------------------------- header

  /// One row: the location icon opens Locations, then the path with the
  /// current folder emphasised. The header's bottom edge doubles as the
  /// storage-usage bar. The active panel gets a tinted header.
  Widget _header(ColorScheme cs) {
    final active = widget.active;
    final bg = active ? activeHeader(cs) : cs.surfaceContainerLow;
    final usage = store.showFreeSpace && p.total > 0 ? (1 - p.free / p.total).clamp(0.0, 1.0) : null;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      color: bg,
      child: Column(children: [
        if (p.tabs.length > 1) _tabs(cs),
        SizedBox(
          height: desktop ? 40 : 50,
          child: Row(children: [
            IconButton(
              tooltip: tr('Locații', 'Locations'),
              visualDensity: desktop ? VisualDensity.compact : null,
              icon: Icon(_rootIcon(), size: desktop ? 19 : 22, color: active ? cs.primary : cs.onSurfaceVariant),
              onPressed: () {
                widget.onActivate();
                widget.onDrawer();
              },
            ),
            Expanded(child: _crumbBar(cs)),
            if (p.hasSelection) _selPill(cs),
            // In the table the column header sorts; the button is for the list view.
            if (!p.table)
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: tr('Sortare', 'Sort'),
                icon: Icon(_sortIcon(), size: 20, color: cs.onSurfaceVariant),
                onPressed: () {
                  widget.onActivate();
                  widget.onAction(PanelAction.sort);
                },
              ),
            _menu(cs),
          ]),
        ),
        // The drive bar already shows the free space on Windows.
        _usageEdge(cs, desktop && store.driveBar ? null : usage, active),
      ]),
    );
  }

  /// Selection count; tapping it clears the selection.
  Widget _selPill(ColorScheme cs) {
    final n = p.selected.length;
    final text = p.selectedBytes > 0 ? '$n · ${fmtSize(p.selectedBytes)}' : '$n';
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Tooltip(
        message: tr('Deselectează tot', 'Clear selection'),
        child: Material(
          color: cs.primary,
          shape: const StadiumBorder(),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: () {
              widget.onActivate();
              p.clearSelection();
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(text,
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onPrimary, fontFeatures: const [FontFeature.tabularFigures()])),
                const SizedBox(width: 4),
                Icon(Icons.close_rounded, size: 15, color: cs.onPrimary),
              ]),
            ),
          ),
        ),
      ),
    );
  }


  String? _dirSize(Entry e) {
    final v = p.dirSizes[e.path];
    return v != null ? _size(v) : (p.measuring.contains(e.path) ? '…' : null);
  }

  /// Desktop: tabs, then the path on one tinted line; every part can be
  /// clicked and the current folder stands out.
  Widget _pathLine(ColorScheme cs) {
    final d = _d(cs);
    final crumbs = p.crumbs();
    final local = !p.remote && p.path.length > 1 && p.path[1] == ':';
    final marked = store.isBookmarked(p.path);
    final dim = cs.onSurfaceVariant;
    Widget btn(IconData icon, String tip, VoidCallback onTap, {Color? color}) => Tooltip(
          message: tip,
          child: InkWell(
            borderRadius: BorderRadius.circular(7),
            hoverColor: d.hover,
            onTap: onTap,
            child: SizedBox(width: 28, height: 26, child: Icon(icon, size: 17, color: color ?? dim)),
          ),
        );
    return Column(children: [
      if (p.tabs.length > 1) ColoredBox(color: d.pathOff, child: _tabs(cs)),
      AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        height: 34,
        color: widget.active ? d.pathOn : d.pathOff,
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Material(
          type: MaterialType.transparency,
          child: Row(children: [
            btn(_rootIcon(), tr('Locații și favorite', 'Locations and bookmarks'), () {
              widget.onActivate();
              widget.onDrawer();
            }, color: widget.active ? cs.primary : null),
            Expanded(
              // The end of a long path stays in view.
              child: LayoutBuilder(builder: (_, box) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true,
                child: Container(
                  constraints: BoxConstraints(minWidth: box.maxWidth),
                  alignment: Alignment.centerLeft,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    for (var i = 0; i < crumbs.length; i++) ...[
                      if (i > 0) Icon(Icons.chevron_right_rounded, size: 15, color: dim.withValues(alpha: 0.6)),
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        hoverColor: d.hover,
                        onTap: i == crumbs.length - 1
                            ? null
                            : () {
                                widget.onActivate();
                                p.go(crumbs[i].$2, focus: crumbs[i + 1].$1);
                              },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                          child: Text(
                            i == 0 && local ? p.path.substring(0, 2).toUpperCase() : crumbs[i].$1,
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.1,
                              fontWeight: i == crumbs.length - 1 ? FontWeight.w700 : FontWeight.w500,
                              color: i == crumbs.length - 1 ? d.onPath : dim,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ]),
                ),
              )),
            ),
            if (!p.table)
              btn(_sortIcon(), tr('Sortare', 'Sort'), () {
                widget.onActivate();
                widget.onAction(PanelAction.sort);
              }),
            btn(marked ? Icons.star_rounded : Icons.star_outline_rounded, marked ? tr('Scoate din favorite', 'Remove bookmark') : tr('Adaugă la favorite', 'Bookmark'), () {
              widget.onActivate();
              widget.onAction(PanelAction.bookmark);
            }, color: marked ? const Color(0xFFE5A823) : null),
            SizedBox(width: 28, height: 26, child: _menu(cs, color: dim)),
          ]),
        ),
      ),
    ]);
  }

  /// Desktop: the line under each list: selected / all, sizes and counts.
  Widget _statusLine(ColorScheme cs) {
    var bytes = 0, files = 0, dirs = 0;
    for (final e in p.selectedEntries) {
      bytes += e.isDir ? p.dirSizes[e.path] ?? 0 : e.size;
      e.isDir ? dirs++ : files++;
    }
    final some = files + dirs > 0;
    final e = widget.active && !some ? p.cursorEntry : null;
    final d = _d(cs);
    final style = TextStyle(
        fontSize: 12.2, fontWeight: FontWeight.w500, color: some ? d.marked : cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    final (sizeW, dateW) = tableCols(context, _width);
    return Container(
      height: 28,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6), width: 0.8))),
      child: isNetList(p.path)
          ? null
          : e != null
              // Active panel, nothing selected: the file under the cursor.
              ? Row(children: [
                  Expanded(child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: style)),
                  Text(e.isDir ? (_dirSize(e) ?? tr('folder', 'folder')) : fmtSizeTc(e.size), style: style),
                  SizedBox(width: dateW > 0 ? dateW : sizeW + 60, child: Text(fmtDeskDate(e.modified), textAlign: TextAlign.right, maxLines: 1, style: style)),
                ])
              : Text(
                  some
                      ? tr('Selectate: ${files + dirs} din ${p.fileCount + p.dirCount}  ·  ${fmtSizeTc(bytes)} din ${fmtSizeTc(p.allBytes)}',
                          'Selected: ${files + dirs} of ${p.fileCount + p.dirCount}  ·  ${fmtSizeTc(bytes)} of ${fmtSizeTc(p.allBytes)}')
                      : tr('Foldere: ${p.dirCount}  ·  Fișiere: ${p.fileCount}  ·  ${fmtSizeTc(p.allBytes)}',
                          'Folders: ${p.dirCount}  ·  Files: ${p.fileCount}  ·  ${fmtSizeTc(p.allBytes)}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
    );
  }

  /// Hairline under the header; the filled part shows how full the storage is.
  Widget _usageEdge(ColorScheme cs, double? usage, bool active) {
    final track = cs.outlineVariant.withValues(alpha: 0.45);
    if (usage == null) return Container(height: 1, color: track);
    final fill = usage > 0.9 ? cs.error : (active ? cs.primary : cs.onSurfaceVariant.withValues(alpha: 0.45));
    return Tooltip(
      message: tr('${fmtSize(p.free)} liber din ${fmtSize(p.total)}', '${fmtSize(p.free)} free of ${fmtSize(p.total)}'),
      child: SizedBox(
        height: 2,
        child: Stack(children: [
          Positioned.fill(child: ColoredBox(color: track)),
          FractionallySizedBox(widthFactor: usage, child: AnimatedContainer(duration: const Duration(milliseconds: 200), color: fill)),
        ]),
      ),
    );
  }

  /// The drive line: disks, FTP, cloud, root, up, and the free space.
  Widget _driveBar(ColorScheme cs) => ValueListenableBuilder(
        valueListenable: volumes,
        builder: (context, list, _) {
          final d = _d(cs);
          final cur = !p.remote && p.path.length > 1 && p.path[1] == ':' ? p.path.substring(0, 2).toUpperCase() : null;
          final here = list.where((v) => v.path.substring(0, 2) == cur).firstOrNull;
          Widget glyph(IconData icon, String tip, VoidCallback onTap) => _barButton(d, tip, false, onTap, Icon(icon, size: 17, color: cs.onSurfaceVariant));
          return SizedBox(
            height: 38,
            child: LayoutBuilder(
              builder: (context, box) => Row(children: [
                Expanded(
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    children: [
                      for (final v in list) _driveButton(cs, d, v, v.path.substring(0, 2) == cur),
                      Container(width: 1, margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 8), color: cs.outlineVariant),
                      _netButton(cs, d, netFtp, Icons.dns_outlined, 'FTP', p.path == netFtp || p.conn?.type == ConnType.ftp),
                      _netButton(cs, d, netCloud, Icons.cloud_outlined, 'Cloud',
                          p.path == netCloud || p.conn?.type == ConnType.gdrive || p.conn?.type == ConnType.onedrive),
                      Container(width: 1, margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 8), color: cs.outlineVariant),
                      glyph(Icons.keyboard_double_arrow_up_rounded, tr('Rădăcina discului', 'Root of the drive'), () {
                        widget.onActivate();
                        if (p.zipFile != null || p.conn != null) {
                          p.go(rootOf(p.path));
                        } else if (here != null) {
                          p.go(here.path);
                        }
                      }),
                      glyph(Icons.arrow_upward_rounded, tr('Un nivel mai sus (Backspace)', 'Up one level (Backspace)'), () {
                        widget.onActivate();
                        if (!p.atRoot && !p.atVolumeRoot) p.up();
                      }),
                    ],
                  ),
                ),
                if (p.total > 0 && box.maxWidth >= 430)
                  Padding(
                    padding: const EdgeInsets.only(left: 8, right: 8),
                    child: Text(
                      tr('${fmtSize(p.free)} liber', '${fmtSize(p.free)} free'),
                      style: TextStyle(fontSize: 12.2, fontWeight: FontWeight.w500, color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ),
              ]),
            ),
          );
        },
      );

  /// Flat button that lights up when it's the current place.
  Widget _barButton(DeskColors d, String tip, bool on, VoidCallback onTap, Widget child) => Tooltip(
        message: tip,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 1),
          child: Material(
            color: on ? d.hot : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              hoverColor: d.hover,
              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 9), child: Center(child: child)),
            ),
          ),
        ),
      );

  /// FTP / Cloud: the saved connections in this panel.
  Widget _netButton(ColorScheme cs, DeskColors d, String list, IconData icon, String label, bool on) => _barButton(
        d,
        tr('Conexiunile $label salvate', 'Saved $label connections'),
        on,
        () {
          widget.onActivate();
          p.go(list);
        },
        Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 16, color: on ? cs.primary : cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(fontSize: 12.6, fontWeight: FontWeight.w600, color: cs.onSurface)),
        ]),
      );

  Widget _driveButton(ColorScheme cs, DeskColors d, Volume v, bool on) {
    final letter = v.path.substring(0, 1);
    final fg = on ? cs.primary : cs.onSurfaceVariant;
    final used = v.total > 0 ? 1 - v.free / v.total : 0.0;
    final glyph = v.removable
        ? Icon(Icons.usb_rounded, size: 15, color: fg)
        : v.network
            ? Icon(Icons.lan_outlined, size: 15, color: fg)
            : CustomPaint(size: const Size(16, 11), painter: _DiskGlyph(fg, used > 0.9 ? cs.error : cs.primary, used));
    return _barButton(
      d,
      '${volumes.label(v)}${v.total > 0 ? ' · ${tr('${fmtSize(v.free)} liber din ${fmtSize(v.total)}', '${fmtSize(v.free)} free of ${fmtSize(v.total)}')}' : ''}',
      on,
      () {
        widget.onActivate();
        final last = p.lastOnDrive['${letter.toUpperCase()}:'];
        p.go(on ? v.path : (last != null && Directory(last).existsSync() ? last : v.path));
      },
      Row(mainAxisSize: MainAxisSize.min, children: [
        glyph,
        const SizedBox(width: 5),
        Text(letter.toUpperCase(), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface)),
      ]),
    );
  }

  IconData _rootIcon() {
    if (p.path == netFtp) return Icons.dns_outlined;
    if (p.path == netCloud) return Icons.cloud_outlined;
    final c = p.conn;
    if (c != null) return connIcon(c.type);
    final v = volumes.of(p.path);
    if (v == null) return Icons.storage_rounded;
    if (desktop) return v.removable ? Icons.usb_rounded : Icons.storage_rounded;
    return v.primary ? Icons.smartphone_rounded : (v.removable ? Icons.sd_card_outlined : Icons.usb_rounded);
  }

  IconData _sortIcon() => switch (p.sort.by) {
        SortBy.name => Icons.sort_by_alpha_rounded,
        SortBy.ext => Icons.extension_outlined,
        SortBy.size => Icons.data_usage_rounded,
        SortBy.date => Icons.schedule_rounded,
      };

  Widget _tabs(ColorScheme cs) => SizedBox(
        height: desktop ? 32 : 34,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: desktop ? const EdgeInsets.fromLTRB(6, 5, 6, 0) : const EdgeInsets.fromLTRB(8, 6, 8, 0),
          itemCount: p.tabs.length,
          separatorBuilder: (_, __) => const SizedBox(width: 4),
          itemBuilder: (_, i) {
            final on = i == p.activeTab;
            return Material(
              color: on ? cs.surface : Colors.transparent,
              borderRadius: BorderRadius.vertical(top: Radius.circular(desktop ? 8 : 10)),
              child: InkWell(
                borderRadius: BorderRadius.vertical(top: Radius.circular(desktop ? 8 : 10)),
                onTap: () {
                  widget.onActivate();
                  p.switchTab(i);
                },
                onLongPress: () => p.closeTab(i),
                child: Padding(
                  padding: const EdgeInsets.only(left: 12, right: 4),
                  child: Row(children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 130),
                      child: Text(p.titleOf(p.tabs[i]),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, fontWeight: on ? FontWeight.w700 : FontWeight.w500, color: on ? cs.primary : cs.onSurfaceVariant)),
                    ),
                    InkResponse(
                      radius: 14,
                      onTap: () => p.closeTab(i),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(Icons.close_rounded, size: 14, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ]),
                ),
              ),
            );
          },
        ),
      );

  Widget _crumbBar(ColorScheme cs) {
    final crumbs = p.crumbs();
    // Keep the current folder in view when the row gets narrower (selection pill).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _crumbs.hasClients) _crumbs.jumpTo(_crumbs.position.maxScrollExtent);
    });
    return LayoutBuilder(builder: (context, box) {
      // The current folder always shows whole: smaller text first, then two
      // lines; the start of the name used to slide out of view.
      final room = box.maxWidth * 0.96 - 8 - (crumbs.length > 1 ? 14 : 0);
      final (size, lines) = _fitTitle(context, crumbs.last.$1, room);
      // Parents show only when their whole name fits; the rest wait to the left,
      // one swipe away. The current folder takes up the slack.
      const arrow = 14.0, pad = 8.0;
      final small = TextStyle(fontSize: 13 * fz, fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.w700 : FontWeight.w500);
      double wide(TextPainter tp, [double max = double.infinity]) {
        tp.layout(maxWidth: max);
        final w = tp.width;
        tp.dispose();
        return w;
      }

      final here = wide(TextPainter(text: TextSpan(text: crumbs.last.$1, style: _titleStyle(context, size)), textDirection: TextDirection.ltr, maxLines: lines), math.max(0, room)) +
          pad +
          (crumbs.length > 1 ? arrow : 0);
      var used = here;
      var all = true;
      for (var i = crumbs.length - 2; i >= 0; i--) {
        final w = wide(TextPainter(
                text: TextSpan(text: crumbs[i].$1, style: DefaultTextStyle.of(context).style.merge(small)),
                textDirection: TextDirection.ltr,
                textScaler: MediaQuery.textScalerOf(context))) +
            pad +
            (i > 0 ? arrow : 0);
        if (used + w > box.maxWidth) {
          all = false;
          break;
        }
        used += w;
      }
      final slack = all ? 0.0 : math.max(0.0, box.maxWidth - used);
      return ListView.builder(
          controller: _crumbs,
          scrollDirection: Axis.horizontal,
          itemCount: crumbs.length,
          itemBuilder: (_, i) {
            final last = i == crumbs.length - 1;
            final (label, path) = crumbs[i];
            return Row(children: [
              if (i > 0) Icon(Icons.chevron_right_rounded, size: 14, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: last
                    ? null
                    : () {
                        widget.onActivate();
                        final next = i + 1 < crumbs.length ? crumbs[i + 1].$1 : null;
                        p.go(path, focus: next);
                      },
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4, vertical: last ? 0 : 6),
                  child: last
                      ? ConstrainedBox(
                          constraints: BoxConstraints(minWidth: slack == 0 ? 0 : here - pad - (i > 0 ? arrow : 0) + slack, maxWidth: math.max(room, here - pad - (i > 0 ? arrow : 0) + slack)),
                          child: Text(label,
                              maxLines: lines,
                              overflow: TextOverflow.ellipsis,
                              textScaler: TextScaler.noScaling,
                              style: _titleStyle(context, size).copyWith(color: widget.active ? cs.primary : cs.onSurface.withValues(alpha: 0.6))),
                        )
                      : Text(label,
                          style: TextStyle(fontSize: 13 * fz, fontWeight: FontWeight.w500, color: cs.onSurfaceVariant.withValues(alpha: 0.8))),
                ),
              ),
            ]);
          },
        );
    });
  }

  Widget _menu(ColorScheme cs, {Color? color}) {
    PopupMenuItem<PanelAction> item(PanelAction a, IconData icon, String text, {bool? checked}) => PopupMenuItem(
          value: a,
          height: desktop ? 32 : 44,
          child: Row(children: [
            Icon(icon, size: desktop ? 17 : 20, color: cs.onSurfaceVariant),
            SizedBox(width: desktop ? 11 : 14),
            Expanded(child: Text(text)),
            if (checked != null) Icon(checked ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded, size: 20, color: checked ? cs.primary : cs.onSurfaceVariant),
          ]),
        );
    final marked = store.isBookmarked(p.path);
    return PopupMenuButton<PanelAction>(
      tooltip: tr('Meniu panou', 'Panel menu'),
      padding: color == null ? const EdgeInsets.all(8) : EdgeInsets.zero,
      iconSize: color == null ? null : 18,
      icon: Icon(color == null ? Icons.more_vert_rounded : Icons.more_horiz_rounded, color: color ?? cs.onSurfaceVariant),
      onOpened: widget.onActivate,
      onSelected: widget.onAction,
      itemBuilder: (_) => [
        item(PanelAction.newTab, Icons.tab_rounded, tr('Tab nou', 'New tab')),
        if (p.tabs.length > 1) item(PanelAction.closeTab, Icons.tab_unselected_rounded, tr('Închide tab-ul', 'Close tab')),
        const PopupMenuDivider(),
        item(PanelAction.sort, Icons.sort_rounded, tr('Sortare', 'Sort')),
        item(PanelAction.filter, Icons.filter_alt_outlined, tr('Filtru rapid', 'Quick filter'), checked: p.filtering),
        item(PanelAction.hidden, Icons.visibility_outlined, tr('Fișiere ascunse', 'Hidden files'), checked: store.showHidden),
        if (!p.remote) item(PanelAction.search, Icons.search_rounded, tr('Caută aici', 'Search here')),
        const PopupMenuDivider(),
        item(PanelAction.selectAll, Icons.select_all_rounded, tr('Selectează tot', 'Select all')),
        item(PanelAction.selectMask, Icons.rule_rounded, tr('Selectează după mască', 'Select by mask')),
        item(PanelAction.invert, Icons.flip_rounded, tr('Inversează selecția', 'Invert selection')),
        const PopupMenuDivider(),
        item(PanelAction.dirSizes, Icons.data_usage_rounded, tr('Mărimea folderelor', 'Folder sizes')),
        item(PanelAction.sameAsOther, Icons.drag_handle_rounded, tr('La fel în celălalt panou', 'Same in other panel')),
        item(PanelAction.bookmark, marked ? Icons.star_rounded : Icons.star_outline_rounded,
            marked ? tr('Scoate din favorite', 'Remove bookmark') : tr('Adaugă la favorite', 'Bookmark')),
        item(PanelAction.copyPath, Icons.content_copy_rounded, tr('Copiază calea', 'Copy path')),
        item(PanelAction.refresh, Icons.refresh_rounded, tr('Reîmprospătează', 'Refresh')),
      ],
    );
  }

  Widget _filterBar(ColorScheme cs) => Container(
        color: cs.surfaceContainerLow,
        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
        child: Row(children: [
          Expanded(
            child: TextField(
              controller: _filter,
              autofocus: true,
              onChanged: p.setFilter,
              style: const TextStyle(fontSize: 14),
              decoration: InputDecoration(
                isDense: true,
                hintText: tr('Filtrează (ex. *.jpg)', 'Filter (e.g. *.jpg)'),
                prefixIcon: const Icon(Icons.filter_alt_outlined, size: 20),
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          IconButton(icon: const Icon(Icons.close_rounded), onPressed: p.toggleFiltering),
        ]),
      );

  // ------------------------------------------------------------------ list

  Widget _list(ColorScheme cs) {
    if (p.loading && p.entries.isEmpty) {
      return const Center(child: SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.5)));
    }
    final h = rowHeight(context);
    final parent = _showParent;
    final count = p.entries.length + (parent ? 1 : 0);

    Widget body;
    if (p.entries.isEmpty) {
      final denied = p.error != null;
      body = ListView(controller: _scroll, physics: const AlwaysScrollableScrollPhysics(), children: [
        if (parent) _parentRow(cs, h),
        SizedBox(
          height: p.lockedOut ? 210 : 160,
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(p.lockedOut ? Icons.lock_outline_rounded : denied ? (p.remote ? Icons.cloud_off_rounded : Icons.lock_outline_rounded) : (p.filter.isNotEmpty ? Icons.filter_alt_off_outlined : Icons.folder_open_rounded),
                size: 40, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
              textAlign: TextAlign.center,
              denied
                  ? (p.remote ? p.error! : tr('Acces refuzat', 'Access denied'))
                  : p.filter.isNotEmpty
                      ? tr('Nimic potrivit', 'No matches')
                      : tr('Folder gol', 'Empty folder'),
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
            ),
            if (p.lockedOut) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.lock_open_rounded, size: 18),
                label: Text(tr('Deblochează', 'Unlock')),
                onPressed: () async {
                  widget.onActivate();
                  if (await store.ensureUnlocked()) p.load();
                },
              ),
            ],
          ]),
        ),
      ]);
    } else if (p.grid) {
      final ext = desktop ? 150.0 : 118.0;
      p.gridCols = (_width / ext).ceil().clamp(1, 99);
      body = Scrollbar(
        controller: _scroll,
        interactive: true,
        thickness: 6,
        radius: const Radius.circular(3),
        child: GridView.builder(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(6, 6, 6, 12),
          gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: ext, childAspectRatio: 0.8),
          itemCount: count,
          itemBuilder: (_, i) {
            if (parent && i == 0) return _parentTile(cs);
            return _tile(cs, p.entries[i - (parent ? 1 : 0)]);
          },
        ),
      );
    } else {
      body = Scrollbar(
        controller: _scroll,
        interactive: true,
        thickness: 6,
        radius: const Radius.circular(3),
        child: ListView.builder(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          itemExtent: p.table ? h : null,
          itemCount: count,
          padding: const EdgeInsets.only(bottom: 8),
          itemBuilder: (_, i) {
            if (parent && i == 0) return _parentRow(cs, h);
            final idx = i - (parent ? 1 : 0);
            final e = p.entries[idx];
            return p.table ? _tableRow(cs, e, h, i) : _row(cs, e, h);
          },
        ),
      );
    }
    final stack = Stack(children: [
      RefreshIndicator(
        onRefresh: () => p.load(keepSelection: true, quiet: true),
        child: body,
      ),
      if (p.loading && p.entries.isNotEmpty)
        const Positioned(left: 0, right: 0, top: 0, child: LinearProgressIndicator(minHeight: 2)),
    ]);
    if (!p.table || p.grid) return stack;
    return Column(children: [_columns(cs), Expanded(child: stack)]);
  }

  // ------------------------------------------------------------- thumbnails

  Widget _tile(ColorScheme cs, Entry e) {
    final sel = p.selected.contains(e.path);
    final cur = e.name == p.cursor && _showCursor;
    final image = e.kind == Kind.image && e.ext != 'svg' && !p.remote;
    final icon = Center(
        child: desktop && e.isDir
            ? Icon(Icons.folder_rounded, size: 68, color: const Color(0xFFE5A823).withValues(alpha: e.hidden ? 0.5 : 1))
            : EntryIcon(e, size: 52 * dz + 10, selected: sel, solid: true));
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _click(e, p.hasSelection),
        onLongPress: () => _press(e, p.hasSelection, sel),
        onSecondaryTapDown: desktop ? (d) => _menu2(e, d.globalPosition) : null,
        onSecondaryTap: desktop ? null : () => _press(e, p.hasSelection, sel),
        child: AnimatedContainer(
          key: cur ? _gridKey : null,
          duration: const Duration(milliseconds: 160),
          margin: const EdgeInsets.all(3),
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: sel ? cs.primary.withValues(alpha: 0.14) : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            border: cur ? Border.all(color: cs.primary, width: 1.5) : null,
          ),
          child: Column(children: [
            Expanded(
              child: desktop
                  ? (canThumb(e) ? DeskThumb(e, px: _tilePx(context), fallback: icon, badge: true) : icon)
                  : image
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(
                        File(e.path),
                        cacheWidth: 280,
                        fit: BoxFit.cover,
                        width: double.infinity,
                        height: double.infinity,
                        gaplessPlayback: true,
                        // The type icon until the picture is decoded (or if it can't be).
                        frameBuilder: (_, child, frame, sync) =>
                            frame == null && !sync ? Center(child: EntryIcon(e, size: 52 * dz + 10, solid: true)) : child,
                        errorBuilder: (_, __, ___) => Center(child: EntryIcon(e, size: 52 * dz + 10, solid: true)),
                      ),
                    )
                  : _docThumb(e) ?? icon,
            ),
            const SizedBox(height: 6),
            // Always two lines tall, so every tile's picture lines up.
            SizedBox(
              height: MediaQuery.textScalerOf(context).scale(12 * store.fontScale * fz) * 1.2 * 2 + 2,
              child: Text(
                // Long names break before the extension, not inside it.
                e.name.lastIndexOf('.') > 0 ? e.name.replaceRange(e.name.lastIndexOf('.'), null, '\u200B${e.name.substring(e.name.lastIndexOf('.'))}') : e.name,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12 * store.fontScale * fz, height: 1.2, color: sel ? cs.primary : (e.hidden ? cs.onSurfaceVariant : cs.onSurface)),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  /// Thumbnail pixels: a few fixed sizes, so they are reused from memory.
  static int _tilePx(BuildContext context) => ((136 * MediaQuery.devicePixelRatioOf(context)) / 64).ceil() * 64;

  static final _thumbs = <String, Future<Uint8List?>>{};
  static final _inTests = Platform.environment.containsKey('FLUTTER_TEST');

  /// First page of a PDF, or the picture Office keeps inside docx/xlsx/pptx.
  Widget? _docThumb(Entry e) {
    if (p.remote || _inTests) return null;
    Widget framed(Widget child) => Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(4),
            boxShadow: const [BoxShadow(color: Color(0x26000000), blurRadius: 4, offset: Offset(0, 1))],
          ),
          clipBehavior: Clip.antiAlias,
          child: child,
        );
    if (e.ext == 'svg') {
      return Center(child: SvgPicture.file(File(e.path), fit: BoxFit.contain, errorBuilder: (_, __, ___) => EntryIcon(e, size: 52 * dz + 10, solid: true)));
    }
    if (e.ext == 'pdf') {
      return Center(
        child: AspectRatio(
          aspectRatio: 0.72,
          child: framed(PdfDocumentViewBuilder.file(
            e.path,
            builder: (_, doc) => doc == null
                ? const SizedBox()
                : PdfPageView(document: doc, pageNumber: 1, alignment: Alignment.center),
          )),
        ),
      );
    }
    if (officeExts.contains(e.ext)) {
      final f = _thumbs.putIfAbsent('${e.path}|${e.modified.millisecondsSinceEpoch}', () => officeThumb(e.path));
      return FutureBuilder<Uint8List?>(
        future: f,
        builder: (_, snap) => snap.data == null
            ? Center(child: EntryIcon(e, size: 52 * dz + 10, solid: true))
            : Center(child: framed(Image.memory(snap.data!, fit: BoxFit.contain, gaplessPlayback: true))),
      );
    }
    return null;
  }

  Widget _parentTile(ColorScheme cs) => Container(
      key: p.cursorOnParent && _showCursor ? _gridKey : null,
      margin: const EdgeInsets.all(3),
      decoration: p.cursorOnParent && _showCursor
          ? BoxDecoration(borderRadius: BorderRadius.circular(12), border: Border.all(color: cs.primary, width: 1.5))
          : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          widget.onActivate();
          p.up(); // one click: ".." is an action, not a file
        },
        child: Column(children: [
          Expanded(child: Center(child: Icon(Icons.subdirectory_arrow_left_rounded, size: 40, color: cs.onSurfaceVariant))),
          const SizedBox(height: 6),
          SizedBox(
            height: MediaQuery.textScalerOf(context).scale(12 * store.fontScale * fz) * 1.2 * 2 + 2 + 6,
            child: Text('..', style: TextStyle(fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ),
        ]),
      ),
    );

  // ----------------------------------------------------------------- table

  double _width = 400;

  /// Column header: tap to sort, tap again to reverse (like TC).
  Widget _columns(ColorScheme cs) {
    final (sizeW, dateW) = tableCols(context, _width);
    final extW = extCol(context, _width);
    final s = store.fontScale;
    final d = _d(cs);
    Widget head(String label, SortBy by, {double? width, TextAlign align = TextAlign.left}) {
      final on = p.sort.by == by;
      final style = TextStyle(
        fontSize: desktop ? 12 : 11.5,
        fontWeight: on ? FontWeight.w700 : FontWeight.w600,
        color: on ? cs.primary : cs.onSurfaceVariant,
        letterSpacing: desktop ? 0 : 0.2,
      );
      final row = Row(
        mainAxisAlignment: align == TextAlign.right ? MainAxisAlignment.end : MainAxisAlignment.start,
        children: [
          Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.clip, style: style)),
          if (on) Icon(p.sort.asc ? Icons.arrow_drop_up_rounded : Icons.arrow_drop_down_rounded, size: 18, color: cs.primary),
        ],
      );
      final cell = InkWell(
        onTap: () {
          widget.onActivate();
          p.setSort(SortOrder(by, on ? !p.sort.asc : (by == SortBy.name || by == SortBy.ext)));
        },
        child: Container(
          height: 28,
          alignment: align == TextAlign.right ? Alignment.centerRight : Alignment.centerLeft,
          padding: desktop && by == SortBy.ext && width != null ? const EdgeInsets.only(left: 8) : null,
          child: row,
        ),
      );
      return width == null ? Expanded(child: cell) : SizedBox(width: width, child: cell);
    }

    return Container(
      decoration: BoxDecoration(
        color: desktop ? d.head : cs.surfaceContainerLowest,
        border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5), width: 0.6)),
      ),
      padding: desktop ? EdgeInsets.only(left: 19 + 24 * s * dz, right: 12) : EdgeInsets.only(left: 12 + 24 * s * dz + 12, right: 12),
      child: Row(children: [
        if (extW > 0) ...[
          head(tr('Nume', 'Name'), SortBy.name),
          head(tr('Ext', 'Ext'), SortBy.ext, width: extW),
        ] else
          head(p.sort.by == SortBy.ext ? tr('Nume · ext', 'Name · ext') : tr('Nume', 'Name'), p.sort.by == SortBy.ext ? SortBy.ext : SortBy.name),
        head(tr('Mărime', 'Size'), SortBy.size, width: sizeW, align: TextAlign.right),
        if (dateW > 0) head(tr('Dată', 'Date'), SortBy.date, width: dateW, align: TextAlign.right),
      ]),
    );
  }

  Widget _tableRow(ColorScheme cs, Entry e, double h, int i) {
    final sel = p.selected.contains(e.path);
    final flash = _flash == e.name;
    final s = store.fontScale;
    final (sizeW, dateW) = tableCols(context, _width);
    final extW = extCol(context, _width);
    final split = extW > 0 && !e.isDir && e.ext.isNotEmpty;
    final selecting = p.hasSelection;
    final dim = cs.onSurfaceVariant;
    // Desktop: selected names turn red, the cursor is a soft filled bar.
    final d = _d(cs);
    final mark = desktop ? d.marked : cs.primary;
    final onCursor = e.name == p.cursor && _showCursor;
    final ink = desktop && e.ext == 'exe' ? d.program : (desktop ? d.text : cs.onSurface);
    final num = TextStyle(fontSize: _numSize, color: sel ? mark : dim, fontWeight: desktop && sel ? FontWeight.w500 : null, fontFeatures: const [FontFeature.tabularFigures()]);
    final line = BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45), width: 0.5);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: desktop ? Colors.transparent : null,
        splashFactory: desktop ? NoSplash.splashFactory : null,
        onTap: () => _click(e, selecting),
        // Long press on touch, right click with a mouse.
        onLongPress: () => _press(e, selecting, sel),
        onSecondaryTapDown: desktop ? (d) => _menu2(e, d.globalPosition) : null,
        onSecondaryTap: desktop ? null : () => _press(e, selecting, sel),
        child: AnimatedContainer(
          key: e.name == p.cursor && _showCursor ? _cursorKey : null,
          duration: desktop ? Duration.zero : Duration(milliseconds: flash ? 120 : 380),
          margin: desktop ? const EdgeInsets.symmetric(horizontal: 5) : null,
          foregroundDecoration: e.name == p.cursor && _showCursor
              ? BoxDecoration(
                  border: Border.all(color: desktop ? _d(cs).cursorLine : cs.primary, width: desktop ? 1 : 1.5),
                  borderRadius: desktop ? BorderRadius.circular(7) : null)
              : null,
          decoration: BoxDecoration(
            borderRadius: desktop ? BorderRadius.circular(7) : null,
            color: desktop && onCursor
                ? d.cursor
                : sel
                ? (desktop ? d.marked.withValues(alpha: 0.08) : cs.primary.withValues(alpha: 0.14))
                : flash
                    ? cs.tertiary.withValues(alpha: 0.18)
                    : Colors.transparent,
            border: desktop ? null : Border(bottom: line),
          ),
          padding: EdgeInsets.only(right: desktop ? 7 : 12),
          child: Row(children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: desktop
                  ? () => _click(e, selecting)
                  : () {
                      widget.onActivate();
                      HapticFeedback.selectionClick();
                      p.toggle(e);
                    },
              child: Padding(
                padding: desktop ? const EdgeInsets.fromLTRB(6, 0, 8, 0) : const EdgeInsets.fromLTRB(12, 0, 12, 0),
                child: SizedBox(
                  height: h,
                  child: Center(
                    child: Opacity(
                      opacity: e.hidden ? 0.5 : 1,
                      child: EntryIcon(e, size: 24 * s * dz, selected: sel && !desktop, plain: !store.thumbnails),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Text(
                split ? e.name.substring(0, e.name.length - e.ext.length - 1) : e.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: desktop ? 13 * s : 14 * s,
                  fontWeight: e.isDir || (desktop && sel) ? FontWeight.w600 : FontWeight.w400,
                  color: sel ? mark : (e.hidden ? dim : ink),
                ),
              ),
            ),
            if (extW > 0)
              SizedBox(
                width: extW,
                child: Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(split ? e.name.substring(e.name.length - e.ext.length) : '',
                      maxLines: 1, overflow: TextOverflow.clip, style: num.copyWith(color: sel ? mark : desktop ? dim : cs.onSurface.withValues(alpha: 0.8))),
                ),
              ),
            SizedBox(
              width: sizeW,
              child: Text(_noMeta(e) ? '' : (e.isDir ? (_dirSize(e) ?? '') : _size(e.size)),
                  textAlign: TextAlign.right, maxLines: 1, style: num),
            ),
            if (dateW > 0)
              SizedBox(
                  width: dateW,
                  child: Text(_noMeta(e) ? '' : (desktop ? fmtDeskDate(e.modified) : fmtListDate(e.modified)), textAlign: TextAlign.right, maxLines: 1, style: num)),
          ]),
        ),
      ),
    );
  }

  Widget _parentRow(ColorScheme cs, double h) {
    final row = _parentRowBody(cs, h);
    if (!(p.cursorOnParent && _showCursor)) return desktop && p.table ? Padding(padding: const EdgeInsets.symmetric(horizontal: 5), child: row) : row;
    return Container(
      key: _cursorKey,
      margin: desktop && p.table ? const EdgeInsets.symmetric(horizontal: 5) : null,
      foregroundDecoration: BoxDecoration(
                  border: Border.all(color: desktop ? _d(cs).cursorLine : cs.primary, width: desktop ? 1 : 1.5),
                  borderRadius: desktop ? BorderRadius.circular(7) : null),
      child: row,
    );
  }

  Widget _parentRowBody(ColorScheme cs, double h) {
    final s = store.fontScale;
    if (p.table) {
      return InkWell(
        onTap: () {
          widget.onActivate();
          p.up(); // one click: ".." is an action, not a file
        },
        child: Container(
          height: h,
          decoration: desktop
              ? BoxDecoration(color: p.cursorOnParent && _showCursor ? _d(cs).cursor : null, borderRadius: BorderRadius.circular(7))
              : BoxDecoration(border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45), width: 0.5))),
          child: Row(children: [
            SizedBox(
                width: (desktop ? 14 : 24) + 24 * s * dz,
                child: Icon(Icons.subdirectory_arrow_left_rounded, size: (desktop ? 22 : 20) * s * dz, color: cs.onSurfaceVariant)),
            Text('..',
                style: desktop
                    ? TextStyle(fontSize: 13 * s, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)
                    : TextStyle(fontSize: 15 * s * fz, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ]),
        ),
      );
    }
    final iconSize = (store.compact ? 38.0 : 44.0) * s * dz;
    return InkWell(
      onTap: () {
        widget.onActivate();
        p.up(); // one click: ".." is an action, not a file
      },
      child: Row(children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 14 * dz + 2, vertical: (store.compact ? 8 : 10) * dz),
          child: SizedBox(
            width: iconSize,
            height: iconSize * 0.62,
            child: Icon(Icons.subdirectory_arrow_left_rounded, size: iconSize * 0.55, color: cs.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: Container(
            height: iconSize * 0.62 + (store.compact ? 16 : 20) * dz,
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5), width: 0.5))),
            child: Text('..', style: TextStyle(fontSize: 16 * s * fz, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ),
        ),
      ]),
    );
  }


  /// Detailed row (Solid Explorer style): full name on up to three lines,
  /// size and date underneath, a hairline between rows.
  Widget _row(ColorScheme cs, Entry e, double h) {
    final sel = p.selected.contains(e.path);
    final flash = _flash == e.name;
    final s = store.fontScale;
    final selecting = p.hasSelection;
    final dim = cs.onSurfaceVariant;
    final iconSize = (store.compact ? 38.0 : 44.0) * s * dz;
    final meta = TextStyle(
      fontSize: 12 * s * fz,
      fontWeight: FontWeight.w400,
      color: sel ? cs.primary.withValues(alpha: 0.8) : dim.withValues(alpha: 0.75),
      fontFeatures: const [FontFeature.tabularFigures()],
      height: 1.2,
    );

    return Material(
      key: e.name == p.focusName ? _focusKey : null,
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _click(e, selecting),
        // Long press on touch, right click with a mouse.
        onLongPress: () => _press(e, selecting, sel),
        onSecondaryTapDown: desktop ? (d) => _menu2(e, d.globalPosition) : null,
        onSecondaryTap: desktop ? null : () => _press(e, selecting, sel),
        child: AnimatedContainer(
          key: e.name == p.cursor && _showCursor ? _cursorKey : null,
          duration: desktop ? Duration.zero : Duration(milliseconds: flash ? 120 : 380),
          foregroundDecoration: e.name == p.cursor && _showCursor
              ? BoxDecoration(
                  border: Border.all(color: desktop ? _d(cs).cursorLine : cs.primary, width: desktop ? 1 : 1.5),
                  borderRadius: desktop ? BorderRadius.circular(7) : null)
              : null,
          color: sel
              ? cs.primary.withValues(alpha: 0.13)
              : flash
                  ? cs.tertiary.withValues(alpha: 0.18)
                  : Colors.transparent,
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // Tapping the icon always toggles selection (quick multi-select).
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: desktop
                  ? () => _click(e, selecting)
                  : () {
                      widget.onActivate();
                      HapticFeedback.selectionClick();
                      p.toggle(e);
                    },
              child: Padding(
                padding: EdgeInsets.fromLTRB(14 * dz + 2, (store.compact ? 9 : 12) * dz, 14 * dz, (store.compact ? 9 : 12) * dz),
                child: Opacity(opacity: e.hidden ? 0.55 : 1, child: EntryIcon(e, size: iconSize, selected: sel, solid: true)),
              ),
            ),
            Expanded(
              child: Container(
                padding: EdgeInsets.fromLTRB(0, (store.compact ? 9 : 12) * dz, 14, (store.compact ? 9 : 12) * dz),
                constraints: BoxConstraints(minHeight: iconSize + (store.compact ? 18 : 24) * dz),
                decoration: BoxDecoration(border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5), width: 0.5))),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  // The whole name, however long: it wraps instead of being cut.
                  Text(
                    e.name,
                    style: TextStyle(
                      fontSize: 15 * s * fz,
                      height: 1.2,
                      fontWeight: e.isDir ? FontWeight.w600 : FontWeight.w400,
                      color: sel ? cs.primary : (e.hidden ? dim : cs.onSurface),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Row(children: [
                    // Date right under the name (folders too), sizes lined up on the right.
                    if (!_noMeta(e)) Text(fmtLongDate(e.modified), style: meta),
                    const Spacer(),
                    if (!_noMeta(e) && (!e.isDir || _dirSize(e) != null)) Text(e.isDir ? _dirSize(e)! : fmtSize(e.size), style: meta),
                  ]),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- footer
}

/// Path shown in dialogs: the raw path is fine for TC users.
String shortPath(String path) {
  final v = volumes.of(path);
  if (v == null) return path;
  final rest = path.substring(v.path.length);
  return '${volumes.label(v)}${rest.isEmpty ? '' : rest}';
}

String panelTitle(Panel p) => p.atRoot ? '/' : nameOf(p.path);

/// A small hard-disk glyph with a fill line showing how full the drive is.
class _DiskGlyph extends CustomPainter {
  _DiskGlyph(this.color, this.fill, this.used);
  final Color color, fill;
  final double used;

  @override
  void paint(Canvas canvas, Size s) {
    final body = RRect.fromRectAndRadius(Rect.fromLTWH(0.75, 0.75, s.width - 1.5, s.height - 1.5), const Radius.circular(2.5));
    canvas.drawRRect(body, Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5);
    // Usage bar inside the case, and the activity light.
    final bar = Rect.fromLTWH(3, s.height - 4.5, (s.width - 9) * used.clamp(0.04, 1.0), 2);
    canvas.drawRRect(RRect.fromRectAndRadius(bar, const Radius.circular(1)), Paint()..color = fill);
    canvas.drawCircle(Offset(s.width - 3.5, 3.5), 1.1, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_DiskGlyph o) => o.color != color || o.fill != fill || o.used != used;
}
