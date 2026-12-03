import 'package:flutter/material.dart';

import 'design.dart';

class SpaceTile {
  const SpaceTile({
    required this.name,
    required this.bytes,
    required this.color,
    this.folderId,
  });

  final String name;
  final int bytes;
  final Color color;
  final int? folderId;
}

/// A binary partition along the longest axis preserves byte proportions
/// while keeping nearby weights legible in a narrow desktop side panel.
List<(Rect, SpaceTile)> layoutSpaceTiles(List<SpaceTile> tiles, Rect area) {
  final result = <(Rect, SpaceTile)>[];
  final usable = tiles.where((tile) => tile.bytes > 0).toList();
  void partition(int start, int end, Rect box, int total) {
    if (end - start == 1) {
      result.add((box, usable[start]));
      return;
    }
    var middle = start + 1;
    var accumulated = usable[start].bytes;
    while (middle < end - 1) {
      final next = accumulated + usable[middle].bytes;
      if ((next * 2 - total).abs() > (accumulated * 2 - total).abs()) break;
      accumulated = next;
      middle++;
    }
    final fraction = accumulated / total;
    if (box.width >= box.height) {
      final cut = box.left + box.width * fraction;
      partition(
        start,
        middle,
        Rect.fromLTRB(box.left, box.top, cut, box.bottom),
        accumulated,
      );
      partition(
        middle,
        end,
        Rect.fromLTRB(cut, box.top, box.right, box.bottom),
        total - accumulated,
      );
    } else {
      final cut = box.top + box.height * fraction;
      partition(
        start,
        middle,
        Rect.fromLTRB(box.left, box.top, box.right, cut),
        accumulated,
      );
      partition(
        middle,
        end,
        Rect.fromLTRB(box.left, cut, box.right, box.bottom),
        total - accumulated,
      );
    }
  }

  if (usable.isNotEmpty && area.width > 0 && area.height > 0) {
    partition(
      0,
      usable.length,
      area,
      usable.fold(0, (sum, tile) => sum + tile.bytes),
    );
  }
  return result;
}

class SpaceMap extends StatelessWidget {
  const SpaceMap({
    super.key,
    required this.tiles,
    required this.total,
    required this.onOpen,
  });

  final List<SpaceTile> tiles;
  final int total;
  final ValueChanged<int> onOpen;

  @override
  Widget build(BuildContext context) {
    if (tiles.every((tile) => tile.bytes <= 0)) {
      return const BlankState(
        icon: Icons.grid_view_rounded,
        title: '没有可显示的文件大小',
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final rect = Offset.zero & constraints.biggest;
        final placed = layoutSpaceTiles(tiles, rect);
        return ClipRect(
          child: Stack(
            children: [
              for (final (box, tile) in placed)
                Positioned.fromRect(
                  rect: box.deflate(box.shortestSide >= 4 ? 1.2 : 0),
                  child: _Tile(tile: tile, total: total, onOpen: onOpen),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({required this.tile, required this.total, required this.onOpen});

  final SpaceTile tile;
  final int total;
  final ValueChanged<int> onOpen;

  @override
  Widget build(BuildContext context) {
    final contrast =
        ThemeData.estimateBrightnessForColor(tile.color) == Brightness.dark
        ? Colors.white
        : ink;
    final ratio = total <= 0 ? 0.0 : tile.bytes / total;
    final description =
        '${tile.name}，${bytesLabel(tile.bytes)}，${percentLabel(ratio)}';
    final folder = tile.folderId;
    return Tooltip(
      message: description,
      child: Material(
        color: tile.color,
        child: InkWell(
          mouseCursor: folder == null
              ? MouseCursor.defer
              : SystemMouseCursors.click,
          onTap: folder == null ? null : () => onOpen(folder),
          focusColor: accent.withValues(alpha: .45),
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 43 || constraints.maxHeight < 25) {
                return const SizedBox.expand();
              }
              return Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.all(7),
                  child: DefaultTextStyle(
                    style: TextStyle(
                      color: contrast,
                      fontSize: 11,
                      height: 1.15,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          tile.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                        if (constraints.maxHeight > 45)
                          Text(
                            bytesLabel(tile.bytes),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: metricStyle,
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
