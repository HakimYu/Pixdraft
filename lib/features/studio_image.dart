import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../data/studio_store.dart';
import '../models/models.dart';

class StudioImage extends StatefulWidget {
  const StudioImage({
    super.key,
    required this.store,
    required this.asset,
    this.fit = BoxFit.contain,
    this.cacheWidth,
    this.cacheHeight,
    this.semanticLabel,
    this.useThumbnailWhileLoading = false,
  });

  final StudioStore store;
  final ImageAsset asset;
  final BoxFit fit;
  final int? cacheWidth, cacheHeight;
  final String? semanticLabel;
  final bool useThumbnailWhileLoading;

  @override
  State<StudioImage> createState() => _StudioImageState();
}

// 原生位图由 Flutter ImageCache 合并同一文件和解码尺寸的请求。
// Web 和 SVG 在创建 provider 前需要读字节，按工作库隔离并限制驻留量。
class _AssetBytes {
  static const _budget = 8 * 1024 * 1024;
  final _cached = <(String, String, String), Uint8List>{};
  final _pending = <(String, String, String), Future<Uint8List>>{};
  int _size = 0;

  Future<Uint8List> read(StudioStore store, ImageAsset asset) {
    final key = (asset.id, asset.path, asset.hash);
    final cached = _cached.remove(key);
    if (cached != null) {
      _cached[key] = cached;
      return SynchronousFuture(cached);
    }
    return _pending.putIfAbsent(
      key,
      () => store
          .readAsset(asset)
          .then((bytes) {
            if (bytes.length <= _budget) {
              _cached[key] = bytes;
              _size += bytes.length;
              while (_size > _budget || _cached.length > 64) {
                _size -= _cached.remove(_cached.keys.first)!.length;
              }
            }
            return bytes;
          })
          .whenComplete(() {
            _pending.remove(key);
          }),
    );
  }
}

class _StudioImageState extends State<StudioImage> {
  static final _caches = Expando<_AssetBytes>();
  Future<Uint8List>? _bytes;

  @override
  void initState() {
    super.initState();
    if (_usesBytes) _read();
  }

  @override
  void didUpdateWidget(covariant StudioImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_usesBytes &&
        (widget.store != oldWidget.store ||
            widget.asset.id != oldWidget.asset.id ||
            widget.asset.path != oldWidget.asset.path ||
            widget.asset.hash != oldWidget.asset.hash ||
            widget.asset.mime != oldWidget.asset.mime)) {
      _read();
    }
  }

  bool get _isSvg => widget.asset.mime == 'image/svg+xml';
  bool get _usesBytes => kIsWeb || _isSvg;
  void _read() {
    final cache = _caches[widget.store] ??= _AssetBytes();
    _bytes = cache.read(widget.store, widget.asset);
  }

  static const _loading = Center(
    child: SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(
        strokeWidth: 2,
        semanticsLabel: '正在读取图片',
      ),
    ),
  );
  static const _error = Center(
    child: Icon(Icons.broken_image_outlined, semanticLabel: '无法读取图片'),
  );

  @override
  Widget build(BuildContext context) {
    if (_usesBytes) {
      return FutureBuilder<Uint8List>(
        future: _bytes,
        builder: (_, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) return _loading;
          final bytes = snapshot.data;
          if (bytes == null) return _error;
          return _isSvg
              ? SvgPicture.memory(
                  bytes,
                  fit: widget.fit,
                  semanticsLabel: widget.semanticLabel,
                  placeholderBuilder: (_) => _loading,
                  errorBuilder: (_, _, _) => _error,
                )
              : _image(MemoryImage(bytes));
        },
      );
    }
    return _image(FileImage(widget.store.fileFor(widget.asset)));
  }

  Widget _image(ImageProvider provider) {
    final resized = widget.cacheWidth != null || widget.cacheHeight != null;
    return Image(
      image: resized
          ? ResizeImage(
              provider,
              width: widget.cacheWidth,
              height: widget.cacheHeight,
              policy: widget.cacheHeight == null
                  ? ResizeImagePolicy.exact
                  : ResizeImagePolicy.fit,
            )
          : provider,
      fit: widget.fit,
      semanticLabel: widget.semanticLabel,
      frameBuilder: widget.useThumbnailWhileLoading
          ? (_, child, frame, synchronous) => frame != null || synchronous
                ? child
                : StudioImage(
                    store: widget.store,
                    asset: widget.asset,
                    fit: widget.fit,
                    cacheWidth: 640,
                    semanticLabel: widget.semanticLabel,
                  )
          : null,
      errorBuilder: (_, _, _) => _error,
    );
  }
}
