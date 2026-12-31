import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import 'image_preview.dart';

/// 按元数据排布，图片仍由 GridView.builder 按视口加载。灯箱返回和
/// 滚动条拖动共用同一份坐标，不需要先构建目标之前的缩略图。
class MasonryLayout extends SliverGridLayout implements SliverGridDelegate {
  MasonryLayout(
    List<GeneratedOutput> images,
    this.width,
    int columns,
    double gap,
  ) : _tiles = [],
      _ends = [] {
    final tileWidth = math.max(1.0, (width - gap * (columns - 1)) / columns);
    final next = List.filled(columns, 0.0);
    var end = 0.0;
    for (final output in images) {
      var column = 0;
      for (var i = 1; i < columns; i++) {
        if (next[i] < next[column]) column = i;
      }
      final asset = output.asset;
      final w = asset.width ?? 0;
      final h = asset.height ?? 0;
      final ratio = w > 0 && h > 0 ? (h / w).clamp(.45, 2.4) : 1.0;
      final tile = SliverGridGeometry(
        scrollOffset: next[column],
        crossAxisOffset: column * (tileWidth + gap),
        mainAxisExtent: tileWidth * ratio,
        crossAxisExtent: tileWidth,
      );
      next[column] = tile.trailingScrollOffset + gap;
      end = math.max(end, tile.trailingScrollOffset);
      _tiles.add(tile);
      _ends.add(end);
    }
  }

  final double width;
  final List<SliverGridGeometry> _tiles;
  final List<double> _ends;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => this;

  @override
  bool shouldRelayout(SliverGridDelegate oldDelegate) => oldDelegate != this;

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) => _tiles[index];

  @override
  double computeMaxScrollOffset(int childCount) =>
      childCount == 0 ? 0 : _ends[childCount - 1];

  // 各列顶部递增，底部取前缀最大值，保证长图不会被相邻短图提前回收。
  int _firstAfter(double offset, {required bool bottom}) {
    var low = 0, high = _tiles.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      final edge = bottom ? _ends[mid] : _tiles[mid].scrollOffset;
      if (edge <= offset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) =>
      math.min(_tiles.length - 1, _firstAfter(scrollOffset, bottom: true));

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) =>
      math.max(0, _firstAfter(scrollOffset, bottom: false) - 1);
}
