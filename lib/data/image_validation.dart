import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_svg/flutter_svg.dart';

void _checkSize(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > 64 * 1024 * 1024) throw const FormatException('图片格式或大小无效（最多 64 MB）');
}

String? _rasterMime(Uint8List bytes) {
  bool starts(List<int> magic, [int offset = 0]) {
    if (bytes.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[offset + i] != magic[i]) return false;
    }
    return true;
  }

  if (starts(const [137, 80, 78, 71, 13, 10, 26, 10])) return 'image/png';
  if (starts(const [255, 216, 255])) return 'image/jpeg';
  if (starts('GIF87a'.codeUnits) || starts('GIF89a'.codeUnits)) return 'image/gif';
  if (starts('RIFF'.codeUnits) && starts('WEBP'.codeUnits, 8)) return 'image/webp';
  return null;
}

// 允许 XML 声明和前导注释，但不把嵌有 SVG 的 HTML 当成图片。
final _svgRoot = RegExp(
  r'^\s*(?:<\?xml\s[^>]*\?>\s*)?(?:<!--(?:[^-]|-(?!-))*-->\s*)*<svg(?:\s|>)',
);

String detectImageMime(Uint8List bytes) {
  _checkSize(bytes);
  final raster = _rasterMime(bytes);
  if (raster != null) return raster;
  if (_svgRoot.hasMatch(utf8.decode(bytes, allowMalformed: true))) return 'image/svg+xml';
  throw const FormatException('无法识别图片格式');
}

Future<({int? width, int? height})> validateImage(Uint8List bytes, String mime) async {
  _checkSize(bytes);
  if (mime == 'image/svg+xml') {
    final svg = utf8.decode(bytes);
    if (!_svgRoot.hasMatch(svg) || RegExp(r'<!DOCTYPE|<!ENTITY|<script|<foreignObject|(?:href|src)\s*=\s*["\x27]\s*(?:https?:|//|file:)|url\s*\(', caseSensitive: false).hasMatch(svg)) throw const FormatException('SVG 内容无效或含外部资源');
    try { await SvgStringLoader(svg).loadBytes(null); } catch (_) { throw const FormatException('SVG 内容无法解析'); }
    return (width: null, height: null);
  }
  if (_rasterMime(bytes) != mime) throw const FormatException('图片内容与格式不符');
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width <= 0 || descriptor.height <= 0 || descriptor.width * descriptor.height > 64000000) throw const FormatException('图片尺寸无效或超过 6400 万像素');
    codec = await descriptor.instantiateCodec(targetWidth: descriptor.width > 64 ? 64 : descriptor.width);
    final frame = await codec.getNextFrame();
    frame.image.dispose();
    return (width: descriptor.width, height: descriptor.height);
  } on FormatException { rethrow; } catch (_) {
    throw const FormatException('图片内容无法解码');
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}
