import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:image_gen/platform/image_export.dart';

Uint8List _u32(int n, [Endian endian = Endian.big]) =>
    (ByteData(4)..setUint32(0, n, endian)).buffer.asUint8List();

List<int> _segment(int marker, List<int> data) => [
  255,
  marker,
  (data.length + 2) >> 8,
  (data.length + 2) & 255,
  ...data,
];

List<int> _app11(int id, int seq, int size, List<int> body) => _segment(0xeb, [
  ...'JP'.codeUnits,
  0,
  id,
  ..._u32(seq),
  ..._u32(size),
  ...'jumb'.codeUnits,
  ...body,
]);

List<int> _chunk(String name, List<int> data) => [
  ...name.codeUnits,
  ..._u32(data.length, Endian.little),
  ...data,
  if (data.length.isOdd) 0,
];

Uint8List _webp(List<int> chunks) => Uint8List.fromList([
  ...'RIFF'.codeUnits,
  ..._u32(chunks.length + 4, Endian.little),
  ...'WEBP'.codeUnits,
  ...chunks,
]);

void main() {
  final description = [
    ..._u32(30),
    ...'jumd'.codeUnits,
    ...'c2pa'.codeUnits,
    0,
    17,
    0,
    16,
    128,
    0,
    0,
    170,
    0,
    56,
    155,
    113,
    3,
    ...'c2pa'.codeUnits,
    0,
  ];
  final jpg = img.encodeJpg(img.Image(width: 3, height: 2));
  Uint8List jpeg(List<int> extra) => Uint8List.fromList([
    255,
    216,
    ..._segment(0xe1, 'Exif\x00\x00caBX'.codeUnits),
    ..._segment(0xe2, 'ICC_PROFILE'.codeUnits),
    ..._app11(2, 1, 38, [...description]..[16] = 1),
    ...extra,
    ...jpg.skip(2),
  ]);

  test('JPEG 只去掉目标 APP11，保留 EXIF、色彩、其他 JUMBF 和完整编码数据', () {
    final ordinary = jpeg([]);
    expect(imageWithoutC2pa(ordinary, 'image/jpeg'), same(ordinary));
    for (final parts in [
      _app11(7, 1, 38, description),
      [
        ..._app11(7, 1, 38, description.take(14).toList()),
        ..._app11(7, 2, 38, description.skip(14).toList()),
      ],
      [
        ..._app11(7, 1, 41, description),
        ..._app11(7, 2, 41, [7, 8, 9]),
      ],
    ]) {
      final input = jpeg(parts);
      final result = imageWithoutC2pa(input, 'image/jpeg');
      expect(result, ordinary);
      expect(input, jpeg(parts));
    }
  });

  test('JPEG 缺段、错序或串入其他实例不会导出不完整副本', () {
    for (final tail in [
      <int>[],
      _app11(7, 3, 41, [7, 8, 9]),
      _app11(9, 2, 41, [7, 8, 9]),
    ]) {
      final input = jpeg([..._app11(7, 1, 41, description), ...tail]);
      expect(
        () => imageWithoutC2pa(input, 'image/jpeg'),
        throwsFormatException,
      );
    }
  });

  test('WebP 按 RIFF 对齐删除 C2PA，保留动画块内同名数据、EXIF 和尾部数据', () {
    final frames = [
      ..._chunk('ANIM', List.filled(6, 0)),
      ..._chunk('ANMF', _chunk('C2PA', [1, 2, 3])),
      ..._chunk('EXIF', [1, 2, 3]),
    ];
    final original = _webp(frames);
    expect(imageWithoutC2pa(original, 'image/webp'), same(original));
    final marked = _webp([
      ...frames,
      ..._chunk('C2PA', [1, 2, 3]),
    ]);
    final before = Uint8List.fromList(marked);
    expect(imageWithoutC2pa(marked, 'image/webp'), original);
    expect(marked, before);
    final input = Uint8List.fromList([...marked, 4, 5]);
    expect(imageWithoutC2pa(input, 'image/webp'), [...original, 4, 5]);
    expect(input, [...marked, 4, 5]);
    expect(
      () => imageWithoutC2pa(
        _webp([
          ...frames,
          ...(_chunk('C2PA', [1])..removeLast()),
        ]),
        'image/webp',
      ),
      throwsFormatException,
    );
  });
}
