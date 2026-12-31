import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/studio_store.dart';
import '../../models/models.dart';
import '../studio_image.dart';

typedef GeneratedOutput = ({StudioTask task, ImageAsset asset, int index});
typedef OutputPosition = ({String taskId, String assetId, int index});

List<GeneratedOutput> generatedOutputs(Iterable<StudioTask> tasks) => [
  for (final task in tasks)
    for (final (index, asset) in task.outputs.indexed)
      (task: task, asset: asset, index: index),
];

extension GeneratedOutputPosition on GeneratedOutput {
  OutputPosition get position =>
      (taskId: task.id, assetId: asset.id, index: index);
}

Widget previewThumbnail(StudioStore store, ImageAsset asset, {BoxFit fit = BoxFit.contain}) => LayoutBuilder(
  builder: (context, constraints) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    // 相近尺寸共用缓存，限制极端宽高比素材的另一边，灯箱仍用原图。
    int bucket(double size) => size.isFinite
        ? ((size * ratio / 64).ceil() * 64).clamp(64, 1280)
        : 1280;
    return StudioImage(
      store: store,
      asset: asset,
      fit: fit,
      cacheWidth: bucket(constraints.maxWidth),
      cacheHeight: bucket(constraints.maxHeight),
    );
  },
);

Widget outputHero({
  Key? key,
  required Object scope,
  required GeneratedOutput output,
  required StudioStore store,
  required Widget child,
}) => Hero(
  key: key,
  // 同一个文件可以出现在多个任务或同一轮的多个位置。
  tag: (scope, output.position),
  createRectTween: (begin, end) => RectTween(begin: begin, end: end),
  flightShuttleBuilder: (_, _, direction, _, _) => StudioImage(
    key: ValueKey(('output-flight', output.position)),
    store: store,
    asset: output.asset,
    cacheWidth: direction == HeroFlightDirection.push ? 640 : null,
    useThumbnailWhileLoading: direction == HeroFlightDirection.pop,
  ),
  child: child,
);

Future<void> revealPreviewThumbnail(
  GlobalKey target,
  GlobalKey viewportKey,
) async {
  final context = target.currentContext;
  final viewport = viewportKey.currentContext?.findRenderObject();
  final box = context?.findRenderObject();
  if (context == null || viewport is! RenderBox || box is! RenderBox) return;
  final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
  if (top < -0.5 || top + box.size.height > viewport.size.height + 0.5) {
    await Scrollable.ensureVisible(context, alignment: .25);
    await WidgetsBinding.instance.endOfFrame;
  }
}

void openImagePreview(
  BuildContext context,
  StudioStore store,
  List<ImageAsset> assets, {
  int initialIndex = 0,
}) {
  if (assets.isEmpty) return;
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => _ImageViewer(
        store: store,
        assets: assets,
        initialIndex: initialIndex,
      ),
    ),
  );
}

Future<void> openOutputPreview(
  BuildContext context,
  StudioStore store, {
  required List<GeneratedOutput> outputs,
  required GeneratedOutput initial,
  required Object heroScope,
  required Future<void> Function(GeneratedOutput) prepareReturn,
  required Future<void> Function(
    BuildContext,
    GeneratedOutput,
    Future<void> Function(),
  )
  showActions,
}) async {
  final index = outputs.indexWhere((item) => item.position == initial.position);
  if (index < 0) return;
  final route = PageRouteBuilder<void>(
    opaque: false,
    transitionDuration: const Duration(milliseconds: 290),
    reverseTransitionDuration: const Duration(milliseconds: 250),
    pageBuilder: (_, _, _) => _ImageViewer(
      store: store,
      assets: [for (final output in outputs) output.asset],
      initialIndex: index,
      generated: (
        outputs: outputs,
        heroScope: heroScope,
        prepareReturn: prepareReturn,
        showActions: showActions,
      ),
    ),
  );
  await Navigator.of(context).push(route);
  await route.completed;
}

typedef _GeneratedPreview = ({
  List<GeneratedOutput> outputs,
  Object heroScope,
  Future<void> Function(GeneratedOutput) prepareReturn,
  Future<void> Function(BuildContext, GeneratedOutput, Future<void> Function())
  showActions,
});

class _ImageViewer extends StatefulWidget {
  const _ImageViewer({
    required this.store,
    required this.assets,
    required this.initialIndex,
    this.generated,
  });
  final StudioStore store;
  final List<ImageAsset> assets;
  final int initialIndex;
  final _GeneratedPreview? generated;
  @override
  State<_ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<_ImageViewer> {
  late final PageController _pager = PageController(
    initialPage: widget.initialIndex + (_loop && _hasMultiple ? 1 : 0),
  );
  late int _index = widget.initialIndex;
  var _activeZoom = GlobalKey<_ZoomableImageState>();
  bool _closing = false, _showingActions = false;
  double _edgeDrag = 0;

  bool get _loop => widget.generated == null;
  bool get _hasMultiple => widget.assets.length > 1;
  bool get _hasPrevious => _hasMultiple && (_loop || _index > 0);
  bool get _hasNext =>
      _hasMultiple && (_loop || _index < widget.assets.length - 1);

  @override
  void dispose() {
    _pager.dispose();
    super.dispose();
  }

  void _turn(bool next) {
    if (_closing || (next ? !_hasNext : !_hasPrevious)) return;
    final target = _index + (next ? 1 : -1) + (_loop ? 1 : 0);
    _pager.animateToPage(
      target,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  void _changed(int index) {
    if (index == _index) return;
    setState(() {
      _index = index;
      _activeZoom = GlobalKey<_ZoomableImageState>();
    });
  }

  Future<void> _close() async {
    if (_closing) return;
    final route = ModalRoute.of(context)!;
    final navigator = Navigator.of(context);
    final generated = widget.generated;
    setState(() => _closing = true);
    try {
      if (generated != null) {
        try {
          // 底层列表可能已删除或重排目标。落点失效也必须能退出灯箱。
          _pager.jumpToPage(_index);
          await Future.wait([
            generated.prepareReturn(generated.outputs[_index]),
            if (_activeZoom.currentState case final zoom?) zoom.fitForReturn(),
          ]);
        } catch (error) {
          debugPrint('预览返回定位失败：$error');
        }
      }
      if (!mounted || !route.isCurrent) return;
      navigator.pop();
      await route.completed;
    } finally {
      if (mounted && route.isActive) setState(() => _closing = false);
    }
  }

  Future<void> _actions(int index) async {
    if (_closing || _showingActions) return;
    final generated = widget.generated!;
    _showingActions = true;
    try {
      await generated.showActions(context, generated.outputs[index], _close);
    } finally {
      _showingActions = false;
    }
  }

  Widget _page(BuildContext context, int index, int page) {
    final generated = widget.generated;
    final active = index == _index;
    final image = _ZoomableImage(
      key: active && !_loop ? _activeZoom : ValueKey((page, _index)),
      store: widget.store,
      asset: widget.assets[index],
      onSwipe: _turn,
      onLongPress: generated == null ? null : () => _actions(index),
    );
    if (!active || generated == null) return image;
    return outputHero(
      scope: generated.heroScope,
      output: generated.outputs[index],
      store: widget.store,
      child: image,
    );
  }

  @override
  Widget build(BuildContext context) {
    final generated = widget.generated != null;
    final animation = generated ? ModalRoute.of(context)!.animation! : null;
    final leftToRight = Directionality.of(context) == TextDirection.ltr;
    final padding = MediaQuery.paddingOf(context);
    final backdropOpacity = animation?.drive(
      CurveTween(curve: const Interval(0, .85, curve: Curves.easeOut)),
    );
    final controlsOpacity = animation?.drive(
      CurveTween(curve: const Interval(.5, 1, curve: Curves.easeOut)),
    );
    final pages = loopingImagePages(
      controller: _pager,
      count: widget.assets.length,
      loop: _loop,
      physics: const NeverScrollableScrollPhysics(),
      onChanged: _changed,
      itemBuilder: _page,
    );
    final controls = SafeArea(
      minimum: const EdgeInsets.all(12),
      child: Stack(
        children: [
          Align(
            alignment: AlignmentDirectional.topStart,
            child: IconButton.filled(
              tooltip: '关闭预览',
              onPressed: _closing ? null : _close,
              icon: const Icon(Icons.close),
            ),
          ),
          if (generated)
            Align(
              alignment: AlignmentDirectional.topEnd,
              child: IconButton.filledTonal(
                tooltip: '图片操作',
                onPressed: _closing ? null : () => _actions(_index),
                icon: const Icon(Icons.more_horiz),
              ),
            ),
          if (_hasMultiple)
            Align(
              alignment: Alignment.bottomCenter,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton.filledTonal(
                    tooltip: '上一张',
                    onPressed: !_closing && _hasPrevious
                        ? () => _turn(false)
                        : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      '${_index + 1}/${widget.assets.length}',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                  IconButton.filledTonal(
                    tooltip: '下一张',
                    onPressed: !_closing && _hasNext ? () => _turn(true) : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    return PopScope<void>(
      canPop: !generated,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && generated) unawaited(_close());
      },
      child: Scaffold(
        backgroundColor: generated ? Colors.transparent : Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (backdropOpacity != null)
              FadeTransition(
                opacity: backdropOpacity,
                child: const ColoredBox(color: Colors.black),
              ),
            IgnorePointer(
              ignoring: _closing,
              child: animation == null
                  ? pages
                  : FadeTransition(opacity: animation, child: pages),
            ),
            // iOS 的返回边缘手势也先准备落点；屏幕其余位置仍用于翻图和平移。
            if (generated && Theme.of(context).platform == TargetPlatform.iOS)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 0,
                width: 20 + (leftToRight ? padding.left : padding.right),
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onHorizontalDragStart: (_) => _edgeDrag = 0,
                  onHorizontalDragUpdate: (details) =>
                      _edgeDrag += details.delta.dx,
                  onHorizontalDragEnd: (details) {
                    final sign = leftToRight ? 1 : -1;
                    if (_edgeDrag * sign > 60 ||
                        (_edgeDrag * sign > 20 &&
                            (details.primaryVelocity ?? 0) * sign > 500)) {
                      unawaited(_close());
                    }
                  },
                ),
              ),
            controlsOpacity == null
                ? controls
                : FadeTransition(opacity: controlsOpacity, child: controls),
          ],
        ),
      ),
    );
  }
}

// 两端各补一张对应图片，滑动结束后归位，避免循环时跨过中间图片。
Widget loopingImagePages({
  required PageController controller,
  required int count,
  required ValueChanged<int> onChanged,
  required Widget Function(BuildContext, int index, int page) itemBuilder,
  ScrollPhysics? physics,
  bool loop = true,
}) {
  final looping = loop && count > 1;
  return NotificationListener<ScrollEndNotification>(
    onNotification: (notification) {
      if (notification.depth == 0 && looping) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!controller.hasClients) return;
          final page = controller.page?.round();
          if (page == 0) controller.jumpToPage(count);
          if (page == count + 1) controller.jumpToPage(1);
        });
      }
      return false;
    },
    child: PageView.builder(
      controller: controller,
      physics: physics,
      itemCount: looping ? count + 2 : count,
      onPageChanged: (i) => onChanged(looping ? (i - 1) % count : i),
      itemBuilder: (context, i) =>
          itemBuilder(context, looping ? (i - 1) % count : i, i),
    ),
  );
}

/// 统一由缩放手势处理图片操作，避免与 PageView 争抢单指、双指手势。
class _ZoomableImage extends StatefulWidget {
  const _ZoomableImage({
    super.key,
    required this.store,
    required this.asset,
    required this.onSwipe,
    this.onLongPress,
  });
  final StudioStore store;
  final ImageAsset asset;
  final ValueChanged<bool> onSwipe;
  final VoidCallback? onLongPress;

  @override
  State<_ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<_ZoomableImage>
    with SingleTickerProviderStateMixin {
  final _transform = TransformationController();
  late final _fit = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
  )..addListener(_fitFrame);
  Matrix4? _beforeFit;
  Offset _drag = Offset.zero;
  Offset _doubleTapPosition = Offset.zero;
  bool _swiping = false;
  bool get _zoomed => _transform.value.getMaxScaleOnAxis() > 1.01;

  void _fitFrame() {
    _transform.value = Matrix4Tween(
      begin: _beforeFit,
      end: Matrix4.identity(),
    ).lerp(Curves.easeOut.transform(_fit.value));
  }

  Future<void> fitForReturn() async {
    if (!_zoomed) return;
    _beforeFit = _transform.value.clone();
    try {
      await _fit.forward().orCancel;
    } on TickerCanceled {
      // 路由已被移除。
    }
  }

  @override
  void dispose() {
    _fit.dispose();
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    onLongPress: widget.onLongPress,
    onSecondaryTap: widget.onLongPress,
    onDoubleTapDown: (details) => _doubleTapPosition = details.localPosition,
    onDoubleTap: () {
      _transform.value = _zoomed
          ? Matrix4.identity()
          : (Matrix4.identity()
              ..translateByDouble(
                -_doubleTapPosition.dx * 2,
                -_doubleTapPosition.dy * 2,
                0,
                1,
              )
              ..scaleByDouble(3, 3, 1, 1));
    },
    child: InteractiveViewer(
      transformationController: _transform,
      minScale: 1,
      maxScale: 8,
      onInteractionStart: (details) {
        _drag = Offset.zero;
        _swiping = !_zoomed && details.pointerCount == 1;
      },
      onInteractionUpdate: (details) {
        if (details.pointerCount != 1 || _zoomed) _swiping = false;
        if (_swiping) _drag += details.focalPointDelta;
      },
      onInteractionEnd: (details) {
        if (_swiping &&
            _drag.dx.abs() > _drag.dy.abs() &&
            (_drag.dx.abs() > 60 ||
                (_drag.dx.abs() > 20 &&
                    details.velocity.pixelsPerSecond.dx.abs() > 500))) {
          widget.onSwipe(_drag.dx < 0);
        }
        if (!_zoomed) _transform.value = Matrix4.identity();
        _swiping = false;
      },
      child: SizedBox.expand(
        child: StudioImage(
          store: widget.store,
          asset: widget.asset,
          useThumbnailWhileLoading: widget.onLongPress != null,
        ),
      ),
    ),
  );
}
