import 'dart:typed_data';

import '../data/image_validation.dart';

/// 只复制保留的容器区间；没有清单时返回同一个对象。
Uint8List imageWithoutC2pa(Uint8List bytes, String mime) {
  if (!const {'image/png', 'image/webp', 'image/jpeg'}.contains(mime)) {
    return bytes;
  }
  _require(detectImageMime(bytes) == mime);
  final data = ByteData.sublistView(bytes);
  final output = BytesBuilder(copy: false);
  var kept = 0;
  void omit(int start, int end) {
    output.add(Uint8List.sublistView(bytes, kept, start));
    kept = end;
  }

  switch (mime) {
    case 'image/png':
      var pos = 8;
      while (true) {
        _require(pos + 12 <= bytes.length);
        final length = data.getUint32(pos);
        final end = pos + length + 12;
        _require(end <= bytes.length);
        final type = data.getUint32(pos + 4);
        if (type == 0x63614258) omit(pos, end); // caBX
        if (type == 0x49454e44) {
          // IEND
          _require(length == 0);
          break;
        }
        pos = end;
      }
    case 'image/webp':
      final limit = data.getUint32(4, Endian.little) + 8;
      _require(limit >= 12 && limit <= bytes.length);
      for (var pos = 12; pos < limit;) {
        _require(pos + 8 <= limit);
        final length = data.getUint32(pos + 4, Endian.little);
        final end = pos + 8 + length + (length & 1);
        _require(end <= limit);
        if (data.getUint32(pos) == 0x43325041) omit(pos, end); // C2PA
        pos = end;
      }
    case 'image/jpeg':
      _jpeg(bytes, data, omit);
  }
  if (kept == 0) return bytes;
  output.add(Uint8List.sublistView(bytes, kept));
  // RIFF 头需要回填；即使只剩一个连续区间也必须复制。
  final result = output.toBytes();
  if (mime == 'image/webp') {
    final size = data.getUint32(4, Endian.little);
    ByteData.sublistView(result)
        .setUint32(4, size - (bytes.length - result.length), Endian.little);
  }
  return result;
}

void _require(bool valid) {
  if (!valid) throw const FormatException('图片容器或清单分段不完整');
}

void _jpeg(Uint8List bytes, ByteData data, void Function(int, int) omit) {
  var pos = 2;
  var scan = false;
  while (pos < bytes.length) {
    if (scan) {
      pos = bytes.indexOf(0xff, pos);
      _require(pos >= 0);
    }
    _require(bytes[pos] == 0xff);
    while (pos < bytes.length && bytes[pos] == 0xff) {
      pos++;
    }
    _require(pos < bytes.length);
    final start = pos - 1;
    final marker = bytes[pos++];
    if (marker == 0xd9) return;
    if (marker == 1 ||
        (marker >= 0xd0 && marker <= 0xd7) ||
        (scan && marker == 0)) {
      continue;
    }
    _require(marker != 0 && marker != 0xd8 && pos + 2 <= bytes.length);
    final length = data.getUint16(pos);
    final end = pos + length;
    _require(length >= 2 && end <= bytes.length);
    scan = marker == 0xda || (scan && marker == 0xdc);
    pos = end;
    if (marker != 0xeb || length < 18) continue;
    final jp = start + 4;
    if (data.getUint16(jp) != 0x4a50 ||
        data.getUint32(jp + 4) != 1 ||
        data.getUint32(jp + 12) != 0x6a756d62) {
      continue; // JP / jumb
    }

    // 每段重复外层 box 头。只拼接 jumd 头和类型 UUID，描述框也可能跨段。
    final box = jp + 8;
    final header = data.getUint32(box) == 1 ? 16 : 8;
    final size = _boxSize(data, box, end);
    final prefix = Uint8List(32);
    var copied = 0;
    void collect(int from, int to) {
      final count = (to - from).clamp(0, prefix.length - copied);
      prefix.setRange(copied, copied + count, bytes, from);
      copied += count;
    }

    collect(box + header, end);
    bool manifest() =>
        _isManifest(ByteData.sublistView(prefix, 0, copied), size - header);
    if (copied == prefix.length && !manifest()) continue;
    var total = end - box;
    var sequence = 1;
    while (total < size) {
      sequence++;
      _require(
        pos + 12 + header < bytes.length &&
            data.getUint16(pos) == 0xffeb &&
            data.getUint32(pos + 4) == data.getUint32(jp) &&
            data.getUint32(pos + 8) == sequence,
      );
      final next = pos + 2 + data.getUint16(pos + 2);
      final body = pos + 12 + header;
      _require(next > body && next <= bytes.length);
      for (var i = 0; i < header; i++) {
        _require(bytes[pos + 12 + i] == bytes[box + i]);
      }
      collect(body, next);
      total += next - body;
      pos = next;
    }
    if (!manifest()) continue;
    _require(total == size);
    omit(start, pos);
  }
  throw const FormatException('缺少 JPEG 结束标记');
}

int _boxSize(ByteData data, int start, int end) {
  final size = data.getUint32(start);
  if (size != 1) return size;
  _require(start + 16 <= end && data.getUint32(start + 8) == 0);
  return data.getUint32(start + 12);
}

bool _isManifest(ByteData data, int available) {
  if (data.lengthInBytes < 8 || data.getUint32(4) != 0x6a756d64) {
    return false; // jumd
  }
  final header = data.getUint32(0) == 1 ? 16 : 8;
  // C2PA Manifest Store: 63327061-0011-0010-8000-00aa00389b71
  if (header + 16 > data.lengthInBytes ||
      data.getUint32(header) != 0x63327061 ||
      data.getUint32(header + 4) != 0x00110010 ||
      data.getUint32(header + 8) != 0x800000aa ||
      data.getUint32(header + 12) != 0x00389b71) {
    return false;
  }
  final size = _boxSize(data, 0, data.lengthInBytes);
  _require(size >= header + 17 && size <= available);
  return true;
}
