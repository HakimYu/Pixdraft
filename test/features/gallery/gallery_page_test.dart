import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:image_gen/platform/background_tasks.dart';
import 'package:image_gen/data/studio_store.dart';
import 'package:image_gen/features/editor/editor_export.dart';
import 'package:image_gen/features/create/create_page.dart';
import 'package:image_gen/features/gallery/gallery_page.dart';
import 'package:image_gen/features/gallery/generated_image_actions.dart';
import 'package:image_gen/features/gallery/image_preview.dart';
import 'package:image_gen/features/gallery/masonry_layout.dart';
import 'package:image_gen/models/models.dart';
import 'package:image_gen/features/studio_image.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:image_gen/platform/background_worker.dart';
import 'package:image_gen/tasks/task_runner.dart';

class _UnusedDatabase implements Database {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LiveStore extends StudioStore {
  _LiveStore(super.db, super.root);

  int fullReads = 0;
  final reads = <Set<String>>[];
  Completer<void>? holdSnapshot;
  Completer<void>? holdChange;

  @override
  Future<String?> apiKey(String id, {String? baseUrl}) async => 'test-only';

  @override
  Future<List<StudioTask>> tasks() async {
    fullReads++;
    final snapshot = await super.tasks();
    if (holdSnapshot case final gate?) await gate.future;
    return snapshot;
  }

  @override
  Future<List<StudioTask>> tasksByIds(Set<String> ids) async {
    reads.add(Set.of(ids));
    final rows = await super.tasksByIds(ids);
    if (holdChange case final gate?) await gate.future;
    return rows;
  }
}

final class _PickedImage extends PlatformFile {
  _PickedImage(this.bytes);
  final Uint8List bytes;
  @override
  Future<int> length() async => bytes.length;
  @override
  Future<Uint8List> readAsBytes() async => bytes;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ImagePicker extends FilePickerPlatform {
  _ImagePicker(this.image);
  final PlatformFile image;
  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => [image];
}

class _HeldClient implements GenerationClient {
  final events = StreamController<GenerationEvent>();
  final started = Completer<void>();

  @override
  Stream<GenerationEvent> generate(GenerationInput input, String apiKey) {
    started.complete();
    return events.stream;
  }

  @override
  void cancel(String taskId) {}
}

class _FakeStore extends StudioStore {
  _FakeStore(this.taskList, [Directory? root]) : super(_UnusedDatabase(), root ?? Directory.systemTemp);

  final List<StudioTask> taskList;

  @override
  Future<Uint8List> readAsset(ImageAsset asset) async => fileFor(asset).readAsBytesSync();

  @override
  Future<List<StudioTask>> tasks() async {
    fullReads++;
    return List.of(taskList);
  }

  int fullReads = 0;
  int groupedReads = 0;
  bool failUpdate = false;
  final reads = <String>[];
  @override
  Future<StudioTask?> task(String id) async {
    reads.add(id);
    return taskList.where((task) => task.id == id).firstOrNull;
  }

  @override
  Future<List<StudioTask>> tasksByIds(Set<String> ids) async {
    if (ids.length == 1) return super.tasksByIds(ids);
    groupedReads++;
    return taskList.where((task) => ids.contains(task.id)).toList();
  }

  @override
  Future<List<Map<String, Object?>>> categories() async => const [];
  final Map<String, Map<String, dynamic>> settings = {};
  final List<Uint8List> saved = [];

  @override
  Future<Map<String, dynamic>?> setting(String key) async => settings[key];

  @override
  Future<void> saveSetting(String key, Map<String, dynamic> value) async {
    settings[key] = value;
  }

  @override
  Future<ImageAsset> saveAsset(Uint8List bytes, String mime, {String? remoteUrl}) async {
    saved.add(bytes);
    return ImageAsset(id: 'saved', path: 'assets/${_hash('saved')}.png', mime: mime, hash: _hash('saved'), bytes: bytes.length);
  }
  @override
  Future<void> updateTask(String id, Map<String, Object?> values) => updateTasks({id}, values);

  @override
  Future<void> updateTasks(Set<String> ids, Map<String, Object?> values) async {
    if (failUpdate) throw StateError('请先停止任务');
    for (final id in ids) {
      _update(id, values);
    }
    refreshTasks(ids);
  }

  void _update(String id, Map<String, Object?> values) {
    final index = taskList.indexWhere((task) => task.id == id);
    final task = taskList[index];
    taskList[index] = StudioTask(input: task.input, status: task.status, createdAt: task.createdAt, outputs: task.outputs, favorite: values.containsKey('favorite') ? values['favorite'] == 1 : task.favorite, categoryId: values.containsKey('category_id') ? values['category_id'] as String? : task.categoryId, deletedAt: values.containsKey('deleted_at') ? DateTime.tryParse(values['deleted_at'] as String? ?? '') : task.deletedAt);
  }
  @override
  Future<void> purgeTasks(Set<String> ids) async {
    taskList.removeWhere((task) => ids.contains(task.id));
    refreshTasks(ids);
  }
}

class _SlowLayoutStore extends _FakeStore {
  _SlowLayoutStore() : super([]);
  final initialRead = Completer<Map<String, dynamic>?>();
  final firstWrite = Completer<void>();
  final writes = <String>[];
  bool _firstRead = true;

  @override
  Future<Map<String, dynamic>?> setting(String key) {
    if (key == 'gallery' && _firstRead) {
      _firstRead = false;
      return initialRead.future;
    }
    return super.setting(key);
  }

  @override
  Future<void> saveSetting(String key, Map<String, dynamic> value) async {
    writes.add(value['layout'] as String);
    if (writes.length == 1) await firstWrite.future;
    await super.saveSetting(key, value);
  }
}

class _SvgStore extends _FakeStore {
  _SvgStore() : super([]);
  int readsOfAsset = 0;
  @override
  Future<Uint8List> readAsset(ImageAsset asset) async {
    readsOfAsset++;
    if (asset.id == 'fail' && readsOfAsset == 1) throw StateError('读取失败');
    return Uint8List.fromList(
      '<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1"/></svg>'.codeUnits,
    );
  }
}

class _CountingParams extends GenerationParams {
  int serializations = 0;
  @override
  Map<String, dynamic> toJson() {
    serializations++;
    return super.toJson();
  }
}

final _provider = ProviderConfig(
  id: 'p1',
  name: '示例供应商',
  baseUrl: 'https://api.example.com/v1',
);

String _hash(String id) =>
    id.codeUnits.map((unit) => unit.toRadixString(16)).join().padRight(64, '0');

ImageAsset _asset(String id) => ImageAsset(
  id: id,
  path: 'assets/${_hash(id)}.png',
  mime: 'image/png',
  hash: _hash(id),
  bytes: 128,
  width: 1024,
  height: 768,
);

StudioTask _task(
  String id, {
  String prompt = '一只猫',
  GenerationParams params = const GenerationParams(),
  TaskStatus status = TaskStatus.done,
  List<ImageAsset> outputs = const [],
  List<ImageAsset> references = const [],
}) => StudioTask(
  input: GenerationInput(
    taskId: id,
    provider: _provider,
    prompt: prompt,
    params: params,
    references: references,
  ),
  status: status,
  createdAt: DateTime(2026, 1, 1),
  outputs: outputs,
);

class _Harness {
  final reused = <GenerationInput>[];
  final retried = <String>[];
  final cancelled = <String>[];
}

Future<_Harness> _pump(
  WidgetTester tester, {
  required List<StudioTask> tasks,
  bool settle = true,
  Directory? root,
  TargetPlatform? platform,
  bool recordFrames = false,
}) async {
  final harness = _Harness();
  final app = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        platform: platform,
        fontFamily: recordFrames && _evidenceFont != null ? 'Evidence' : null,
      ),
      home: GalleryPage(
        store: _FakeStore(tasks, root),
        reuse: harness.reused.add,
        retry: (id) async => harness.retried.add(id),
        cancel: (id) async => harness.cancelled.add(id),
      ),
    );
  await tester.pumpWidget(recordFrames
      ? RepaintBoundary(key: _evidenceKey, child: app)
      : app);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // 运行中的任务带无限 LinearProgressIndicator，不能 pumpAndSettle。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
  return harness;
}

final _evidenceDir = Platform.environment['PIXDRAFT_PREVIEW_EVIDENCE'];
final _evidenceFont = Platform.environment['PIXDRAFT_PREVIEW_FONT'];
const _evidenceKey = ValueKey('preview-evidence');

Future<void> _saveFrame(WidgetTester tester, String name) async {
  if (_evidenceDir == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(_evidenceKey));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('$_evidenceDir/$name.png').writeAsBytes(png.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

Finder _flight(String taskId, String assetId, int index) => find.byKey(
  ValueKey(('output-flight', (taskId: taskId, assetId: assetId, index: index))),
);

Finder _thumbnail(String taskId, String assetId, int index) =>
    find.byWidgetPredicate((widget) {
      if (widget is! Hero) return false;
      return switch (widget.tag) {
        (_, final OutputPosition position) =>
          position == (taskId: taskId, assetId: assetId, index: index),
        _ => false,
      };
    });

Future<void> _paintSample(Directory root, String name, Color color, Size size) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  // 本地绘制的测试图。尺寸和颜色不同，可从画面分辨输出位置。
  final bounds = Offset.zero & size;
  canvas.drawRect(bounds, Paint()..shader = const LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xff35425f), Color(0xffe2a37d)],
  ).createShader(bounds));
  canvas.drawCircle(Offset(size.width * .7, size.height * .27), size.shortestSide * .11,
      Paint()..color = const Color(0xffffdfb4));
  canvas.drawPath(Path()
    ..moveTo(0, size.height * .68)
    ..lineTo(size.width * .29, size.height * .33)
    ..lineTo(size.width * .53, size.height * .64)
    ..lineTo(size.width * .75, size.height * .46)
    ..lineTo(size.width, size.height * .72)
    ..lineTo(size.width, size.height)
    ..lineTo(0, size.height)
    ..close(), Paint()..color = color);
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.width.toInt(), size.height.toInt());
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File('${root.path}/${_asset(name).path}').writeAsBytes(png.buffer.asUint8List());
  image.dispose();
  picture.dispose();
}

Future<void> _decodeSamples(WidgetTester tester, Directory root, List<String> ids) =>
    _decodeFiles(tester, [for (final id in ids) File('${root.path}/${_asset(id).path}')]);

Future<void> _decodeFiles(WidgetTester tester, List<File> files) async {
  await tester.runAsync(() async {
    for (final file in files) {
      final image = FileImage(file);
      for (final provider in [
        for (final side in [64, 128, 192])
          ResizeImage(image, width: side, height: side, policy: ResizeImagePolicy.fit),
        // 390 宽的双列瀑布流中，竖图按非正方形尺寸解码。
        ResizeImage(image, width: 192, height: 256, policy: ResizeImagePolicy.fit),
        ResizeImage(image, width: 320, height: 384, policy: ResizeImagePolicy.fit),
        ResizeImage.resizeIfNeeded(640, null, image),
        image,
      ]) {
        final stream = provider.resolve(ImageConfiguration.empty);
        final ready = Completer<void>();
        final listener = ImageStreamListener(
          (info, _) {
            info.dispose();
            ready.complete();
          },
          onError: (error, stack) => ready.completeError(error, stack),
        );
        stream.addListener(listener);
        try {
          await ready.future;
        } finally {
          stream.removeListener(listener);
        }
      }
    }
  });
}

/// 详情页比默认 800x600 高，放大视口避免测试里滚动翻页控件。
void _tallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  late Directory root;
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  Uint8List sample(String name) => File('${root.path}/${_asset(name).path}').readAsBytesSync();

  Future<_LiveStore> openLocal(WidgetTester tester) async {
    final store = (await tester.runAsync(() async {
      final dir = await root.createTemp('live-');
      final opened = await StudioStore.open(factory: databaseFactoryFfiNoIsolate, directory: dir);
      return _LiveStore(opened.db, dir);
    }))!;
    addTearDown(store.close);
    return store;
  }

  testWidgets('Android 生成中切回，按窗口与 metrics 恢复输入和抽屉占位', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 850);
    addTearDown(tester.view.reset);
    final store = await openLocal(tester);
    await store.saveProvider(_provider);
    await store.enqueue(_task('running', prompt: '晨雾').input);
    await store.startAttempt('running');
    const ime = MethodChannel('image_gen/ime');
    final messenger = tester.binding.defaultBinaryMessenger;
    var visible = true;
    messenger.setMockMethodCallHandler(ime, (call) async {
      expect(call.method, 'isVisible');
      return visible;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ime, null));
    await tester.pumpWidget(RepaintBoundary(key: _evidenceKey, child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: _evidenceFont == null ? null : 'Evidence'),
      home: CreatePage(
        store: store, submit: (_) async {}, retry: (_) async {}, cancel: (_) async {},
        openSettings: () {}, openProviders: () {},
      ),
    )));
    Future<void> paint() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
    }
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    void away() {
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.paused);
    }
    void resume() {
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      store.refresh();
    }
    const keyboard = FakeViewPadding(bottom: 284);
    const closed = FakeViewPadding();
    final prompt = find.byKey(const ValueKey('generation-prompt'));
    final header = find.byKey(const ValueKey('open-composer'));
    final sheet = find.byKey(const ValueKey('persistent-composer'));
    final gallery = find.byKey(const ValueKey('gallery-results'));
    void check(double bottom, double extent) {
      final controller = tester.widget<DraggableScrollableSheet>(sheet).controller!;
      expect(controller.size, closeTo(extent, .001));
      expect(tester.getBottomLeft(sheet).dy, closeTo(bottom, 1));
      expect(tester.getBottomLeft(gallery).dy, closeTo(tester.getTopLeft(header).dy, 1));
      expect(tester.takeException(), isNull);
    }
    await paint();
    expect(find.byTooltip('停止生成'), findsOneWidget);
    final collapsed = tester.widget<DraggableScrollableSheet>(sheet).minChildSize;
    final searchBox = find.widgetWithIcon(TextField, Icons.search);
    await tester.enterText(searchBox, '晨雾');
    tester.view.viewInsets = keyboard;
    await paint();
    check(566, tester.widget<DraggableScrollableSheet>(sheet).minChildSize);
    away();
    tester.view.viewInsets = closed;
    resume();
    await paint();
    check(850, collapsed);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.tap(header);
    await paint();
    await tester.enterText(prompt, '云海与晨光');
    tester.view.viewInsets = keyboard;
    await paint();
    check(566, .94);
    await _saveFrame(tester, 'ime-open');
    away();
    resume();
    await paint();
    check(566, .94); // 系统仍显示键盘。
    expect(tester.widget<TextField>(prompt).focusNode!.hasFocus, isTrue);
    away();
    visible = false;
    resume();
    await paint();
    await _saveFrame(tester, 'ime-return');
    check(850, .94); // 窗口已隐藏，Flutter 的旧 inset 尚未归零。
    tester.view.viewInsets = closed;
    await paint();
    check(850, .94);
    expect((await store.readDraft()).draft?['prompt'], '云海与晨光');
    await tester.tap(prompt);
    await tester.enterText(prompt, '云海与晨光，远山');
    tester.view.viewInsets = keyboard;
    await paint();
    check(566, .94);
    away();
    tester.view.viewInsets = closed; // metrics 先于 resumed。
    resume();
    await paint();
    check(850, .94);
    expect(tester.widget<TextField>(prompt).controller!.text, '云海与晨光，远山');
    tester.widget<DraggableScrollableSheet>(sheet).controller!.jumpTo(.5);
    await paint();
    final search = find.widgetWithIcon(TextField, Icons.search);
    await tester.enterText(search, '晨雾');
    tester.view.viewInsets = keyboard;
    visible = true;
    await paint();
    away();
    resume();
    await paint();
    check(566, .5);
    tester.view.viewInsets = closed;
    await paint();
    check(850, .5);
    expect(find.byTooltip('停止生成'), findsOneWidget);
    await _saveFrame(tester, 'ime-search');
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.tap(header);
    await paint();
    await tester.enterText(prompt, '继续输入');
    expect(tester.widget<TextField>(prompt).controller!.text, '继续输入');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('恢复全量快照尚未返回时，SQLite 导入、批量移除和撤销不被旧快照卡住或覆盖', (tester) async {
    _tallView(tester);
    final store = await openLocal(tester);
    final asset = (await tester.runAsync(() => store.saveAsset(sample('mist'), 'image/png')))!;
    await store.importAsset(asset, _provider);
    await store.importAsset(asset, _provider);
    final old = (await store.tasks()).map((task) => task.id).toSet();
    final changes = <Set<String>?>[];
    store.addListener(() => changes.add(store.changedTaskIds));
    await tester.pumpWidget(MaterialApp(home: GalleryPage(
      store: store, reuse: (_) {}, retry: (_) async {}, cancel: (_) async {},
    )));
    await tester.pump();
    expect(find.text('2 个任务'), findsOneWidget);
    final gate = store.holdSnapshot = Completer<void>();
    store.refresh();
    await tester.pump();
    await store.importAsset(asset, _provider);
    final added = changes.last!.single;
    await store.updateTasks(old, {'deleted_at': DateTime.now().toUtc().toIso8601String()});
    await tester.pump();
    await tester.pump();
    expect(changes, [null, {added}, old]);
    expect((await store.db.query('tasks', where: 'deleted_at IS NULL')).single['id'], added);
    expect(find.text('1 个任务'), findsOneWidget);
    expect(find.byKey(ValueKey('task-$added-card')), findsOneWidget);
    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('1 个任务'), findsOneWidget);
    await store.updateTasks(old, {'deleted_at': null});
    await tester.pump();
    await tester.pump();
    expect(find.text('3 个任务'), findsOneWidget);
    // 同 ID 的旧增量读取异常退出时，不能破坏较新的删除或卡住下一次通知。
    final stale = store.holdChange = Completer<void>();
    store.refreshTasks(old);
    await tester.pump();
    store.holdChange = null;
    await store.updateTasks(old, {'deleted_at': DateTime.now().toUtc().toIso8601String()});
    await tester.pump();
    stale.completeError(StateError('过期的读取失败'));
    await tester.pump();
    await tester.pump();
    expect(find.text('读取作品失败，请重试'), findsNothing);
    expect(find.text('1 个任务'), findsOneWidget);
    await store.purgeTasks(old);
    await tester.pump();
    expect(await store.tasksByIds(old), isEmpty);
    expect(store.fullReads, 3); // 一次查询旧 ID、初始加载、恢复快照。
  });

  testWidgets('独立 SQLite 前后台经服务端口逐张呈现，流未结束时历史和任务中心可导入、删除', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(860, 940);
    addTearDown(tester.view.reset);
    final store = await openLocal(tester);
    final count = ValueNotifier(0);
    late _HeldClient client;
    late _LiveStore worker;
    late TaskRunner runner;
    late BackgroundTaskHandler handler;
    late Future<void> running;
    late ImageAsset imported;
    late String old;
    await tester.runAsync(() async {
      final db = await StudioStore.open(factory: databaseFactoryFfi, directory: store.root);
      client = _HeldClient();
      worker = _LiveStore(db.db, store.root);
      await worker.saveProvider(_provider);
      imported = await worker.saveAsset(sample('ember'), 'image/png');
      await worker.importAsset(imported, _provider);
      old = (await worker.tasks()).single.id;
      await worker.enqueue(GenerationInput(
        taskId: 'live', provider: _provider, prompt: '山间薄雾',
        params: const GenerationParams(count: 2),
      ));
      await BackgroundTasks.init();
      runner = TaskRunner(worker, client);
      handler = BackgroundTaskHandler.forTesting(worker, runner);
    });
    await _decodeFiles(tester, [store.fileFor(imported)]);
    final events = BackgroundTasks.changes.listen((id) => store.refresh(taskId: id));
    addTearDown(() async {
      await events.cancel();
      await handler.onDestroy(DateTime.now(), false);
      await client.events.close();
      await running;
      await worker.close();
      BackgroundTasks.previews.clear();
      count.dispose();
    });
    Widget page(bool center) => Expanded(child: GalleryPage(
      title: center ? '任务中心' : '作品',
      onBackToWorks: center ? () {} : null,
      activeCount: center ? null : count,
      store: store, reuse: (_) {}, retry: (_) async {}, cancel: runner.cancel,
    ));
    await tester.pumpWidget(RepaintBoundary(key: _evidenceKey, child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: _evidenceFont == null ? null : 'Evidence'),
      home: Row(children: [page(false), page(true)]),
    )));
    // 在同一 SendPort 发送标记，等之前的消息送达，绝不手动刷新前台。
    Future<void> render() async {
      await tester.runAsync(() async {
        final delivered = Completer<void>();
        void receive(Object data) {
          if (data == 'barrier') delivered.complete();
        }
        FlutterForegroundTask.addTaskDataCallback(receive);
        FlutterForegroundTask.sendDataToMain('barrier');
        await delivered.future.timeout(const Duration(seconds: 3));
        FlutterForegroundTask.removeTaskDataCallback(receive);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }
    await tester.pump();
    await tester.runAsync(() async {
      running = runner.drain();
      await client.started.future.timeout(const Duration(seconds: 5));
      client.events.add(GenerationEvent('preview', bytes: sample('tide')));
      await Future<void>.delayed(Duration.zero);
    });
    await render();
    expect(count.value, 1);
    expect(BackgroundTasks.previews.keys, ['live']);
    expect(store.reads, [{'live'}, {'live'}]);
    final history = find.byKey(const ValueKey('task-live-card'));
    final queue = find.byKey(const ValueKey('queue-live'));
    Future<void> output(String name) async {
      await tester.runAsync(() async {
        final attached = Completer<void>();
        void saved() => attached.complete();
        worker.addListener(saved);
        client.events.add(GenerationEvent('image', key: name, bytes: sample(name)));
        await attached.future.timeout(const Duration(seconds: 5));
        worker.removeListener(saved);
      });
      final saved = (await store.task('live'))!.outputs.last;
      await _decodeFiles(tester, [store.fileFor(saved)]);
      await render();
    }
    await output('mist');
    final first = (await store.task('live'))!;
    expect(first.status, TaskStatus.running);
    expect(first.outputs, hasLength(1));
    expect(_thumbnail('live', first.outputs.single.id, 0), findsOneWidget);
    expect(BackgroundTasks.previews, isEmpty);
    for (final card in [history, queue]) {
      final bitmap = find.descendant(of: card, matching: find.byType(RawImage));
      expect(tester.widget<RawImage>(bitmap).image, isNotNull);
      expect(find.descendant(of: card, matching: find.byType(LinearProgressIndicator)), findsOneWidget);
    }
    expect(find.text('进行中 1'), findsOneWidget);
    expect(find.textContaining('已保存 1 张'), findsOneWidget);
    await _saveFrame(tester, 'live-first');
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _ImagePicker(_PickedImage(sample('tide')));
    addTearDown(() => FilePickerPlatform.instance = original);
    final pick = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.add_photo_alternate_outlined)).onPressed!;
    await tester.runAsync(() async {
      final inserted = Completer<void>();
      void saved() => inserted.complete();
      store.addListener(saved);
      pick();
      await inserted.future.timeout(const Duration(seconds: 5));
      store.removeListener(saved);
    });
    final asset = (await tester.runAsync(() async {
      final added = (await store.db.query('tasks', where: 'id NOT IN (?,?)', whereArgs: [old, 'live'])).single;
      return (await store.task(added['id'] as String))!.outputs.single;
    }))!;
    expect(asset.id, isNot(imported.id));
    await _decodeFiles(tester, [store.fileFor(asset)]);
    await render();
    expect(find.text('全部 3'), findsOneWidget);
    final oldCard = find.byKey(ValueKey('task-$old-card'));
    await tester.tap(find.descendant(of: oldCard, matching: find.byTooltip('移入回收站')));
    await render();
    expect(oldCard, findsNothing);
    expect(find.text('导入的图片'), findsNWidgets(2));
    expect(find.text('全部 2'), findsOneWidget);
    expect(find.text('2 个任务'), findsOneWidget);
    expect((await store.task(old))!.deletedAt, isNotNull);
    expect((await store.db.query('tasks', where: 'deleted_at IS NULL')), hasLength(2));
    expect(count.value, 1);
    await _saveFrame(tester, 'live-edits');
    await output('fern');
    expect(find.text('2 张'), findsOneWidget);
    expect(find.textContaining('已保存 2 张'), findsOneWidget);
    expect((await store.task('live'))!.status, TaskStatus.running);
    await tester.runAsync(() async {
      await client.events.close();
      await running;
    });
    await render();
    expect(find.text('进行中 0'), findsOneWidget);
    expect(find.text('已结束 2'), findsOneWidget);
    expect(count.value, 0);
    expect((await store.task('live'))!.status, TaskStatus.done);
    expect(store.fullReads, 2); // 两个独立视图各自只加载一次。
    await _saveFrame(tester, 'live-settled');
  });

  testWidgets('有作品也默认历史，三种视图按顺序显示、即时切换且不重读图库', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.reset);
    await _decodeSamples(tester, root, ['mist', 'ember']);
    final portrait = ImageAsset.fromJson({..._asset('ember').toJson(), 'width': 450, 'height': 640});
    await _pump(tester, root: root, recordFrames: true, tasks: [
      _task('a', prompt: '薄雾', outputs: [_asset('mist')]),
      _task('b', prompt: '晚霞', outputs: [portrait]),
    ]);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    const modes = {'历史': 'history', '瀑布流': 'masonry', '网格': 'grid'};
    void checkSelection(String label) {
      var right = 0.0;
      for (final name in modes.keys) {
        final chip = find.widgetWithText(ChoiceChip, name);
        expect(chip.hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(chip).dx, greaterThan(right));
        right = tester.getBottomRight(chip).dx;
        expect(tester.widget<ChoiceChip>(chip).selected, name == label);
      }
    }
    checkSelection('历史');
    expect(store.settings, isEmpty);
    await _saveFrame(tester, 'layout-default');
    for (final label in ['瀑布流', '网格', '历史']) {
      await tester.tap(find.text(label));
      await tester.pump();
      checkSelection(label);
      if (label == '历史') {
        expect(find.text('薄雾'), findsOneWidget);
        expect(find.byType(GridView), findsNothing);
      } else {
        final grid = tester.widget<GridView>(find.byType(GridView));
        expect(grid.gridDelegate, label == '瀑布流'
            ? isA<MasonryLayout>()
            : isA<SliverGridDelegateWithFixedCrossAxisCount>());
      }
      await tester.pumpAndSettle();
      expect(store.settings['gallery'], {'layout': modes[label]});
      await _saveFrame(tester, 'layout-${modes[label]}');
    }
    expect(store.fullReads, 1);
    expect(store.reads, isEmpty);
  });

  testWidgets('迟到的偏好不覆盖主动点选历史，快速切换后重建等待最后一次写入', (tester) async {
    final store = _SlowLayoutStore();
    Future<void> mount() async {
      await tester.pumpWidget(MaterialApp(home: GalleryPage(
        store: store, reuse: (_) {}, retry: (_) async {}, cancel: (_) async {},
      )));
      await tester.pumpAndSettle();
    }
    await mount();
    await tester.tap(find.text('历史'));
    store.initialRead.complete({'layout': 'masonry'});
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '历史')).selected, isTrue);
    for (final label in ['瀑布流', '网格']) {
      await tester.tap(find.text(label));
      await tester.pump();
      expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label)).selected, isTrue);
    }
    expect(store.writes, ['history']);
    await tester.pumpWidget(const SizedBox.shrink());
    await mount();
    store.firstWrite.complete();
    await tester.pumpAndSettle();
    expect(store.settings['gallery'], {'layout': 'grid'});
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '网格')).selected, isTrue);
  });

  testWidgets('连续移入回收站只撤销最近一批，再次移入的提示六秒后消失', (tester) async {
    final tasks = [_task('a'), _task('b')];
    await _pump(tester, tasks: tasks);
    Future<void> trashFirst() async {
      await tester.tap(find.byTooltip('移入回收站').first);
      await tester.pumpAndSettle();
      expect(find.text('撤销'), findsOneWidget);
    }

    await trashFirst();
    await tester.pump(const Duration(seconds: 3));
    await trashFirst();
    await tester.pump(const Duration(seconds: 4));
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(tasks.first.deletedAt, isNotNull);
    expect(tasks.last.deletedAt, isNull);
    expect(find.byType(SnackBar), findsNothing);

    await trashFirst();
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('撤销'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(tasks.last.deletedAt, isNotNull);
  });

  testWidgets('保存成功不覆盖偏好错误，四秒后可显示两秒的成功提示', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final messenger = tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger));
    final feedback = ImageSaveFeedback();
    feedback.preferenceFailed(messenger);
    await tester.pumpAndSettle();
    feedback.saved(messenger);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('未能记住保存偏好，本次仍生效'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    feedback.saved(messenger);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('图片已保存'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('瀑布流长历史按原图比例懒加载，长按多选可一次撤销', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.reset);
    final tasks = [
      for (var i = 0; i < 2000; i++)
        _task('m$i', outputs: [ImageAsset.fromJson({..._asset('a1').toJson(),
          'width': 800, 'height': i.isEven ? 1200 : 600})]),
    ];
    final store = _FakeStore(tasks, root);
    await tester.pumpWidget(MaterialApp(home: GalleryPage(
      store: store, reuse: (_) {}, retry: (_) async {}, cancel: (_) async {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('瀑布流'));
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey('task-m0-0'));
    final second = find.byKey(const ValueKey('task-m1-0'));
    expect(tester.getSize(first).height, closeTo(tester.getSize(second).height * 2, 1));
    expect(find.byType(Card).evaluate().length, lessThan(20));
    await tester.longPress(first);
    await tester.pumpAndSettle();
    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 项'), findsOneWidget);
    await tester.tap(find.byTooltip('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移入回收站'));
    await tester.pumpAndSettle();
    expect(tasks.take(2).every((task) => task.deletedAt != null), isTrue);
    expect(store.groupedReads, 1);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(tasks.every((task) => task.deletedAt == null), isTrue);
    expect(store.groupedReads, 2);
    final scroll = tester.widget<GridView>(find.byType(GridView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('task-m1999-0')).hitTestable(), findsOneWidget);
    expect(first, findsNothing);
    expect(store.fullReads, 1);
  });

  testWidgets('任务在宽屏并排，缩窄保留选择', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 760);
    addTearDown(tester.view.reset);
    await _pump(tester, tasks: [_task('a'), _task('b')]);
    final cards = [for (final id in ['a', 'b']) find.byKey(ValueKey('task-$id-card'))];
    final wide = cards.map(tester.getTopLeft).toList();
    expect(wide.first.dy, wide.last.dy);
    expect(wide.first.dx, isNot(wide.last.dx));
    await tester.longPress(cards.first);
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 项'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 760);
    await tester.pumpAndSettle();
    final narrow = cards.map(tester.getTopLeft).toList();
    expect(narrow.first.dx, narrow.last.dx);
    expect(narrow.first.dy, lessThan(narrow.last.dy));
    expect(find.text('已选择 1 项'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });


  testWidgets('状态筛选可以回到全部，搜索清空恢复历史', (tester) async {
    await _pump(tester, tasks: [_task('a', prompt: '成功任务'), _task('b', prompt: '失败任务', status: TaskStatus.error)]);
    await tester.tap(find.byTooltip('筛选状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('失败').last);
    await tester.pumpAndSettle();
    expect(find.text('成功任务'), findsNothing);
    expect(find.text('失败任务'), findsOneWidget);
    await tester.tap(find.byTooltip('筛选状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部状态').last);
    await tester.pumpAndSettle();
    expect(find.text('成功任务'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '不存在');
    await tester.pumpAndSettle();
    expect(find.byType(Card), findsNothing);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.byType(Card), findsNWidgets(2));
  });

  testWidgets('长历史只重读变更任务，生成中可删除其他任务但不能直接删除当前任务', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.reset);
    final tasks = [for (var i = 0; i < 2000; i++) _task('old-$i')];
    await _pump(tester, tasks: tasks);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    final scroll = tester.widget<RawScrollbar>(find.byType(RawScrollbar)).controller!;
    final current = find.byKey(const ValueKey('task-new-card'));
    final old = find.byKey(const ValueKey('task-old-0-card'));
    final trash = find.byTooltip('移入回收站');
    tasks.insert(0, _task('new', status: TaskStatus.queued));
    store.refresh(taskId: 'new');
    tasks[0] = _task('new', status: TaskStatus.running);
    store.refresh(taskId: 'new');
    await tester.pump();
    await tester.pump();
    expect(find.descendant(of: current, matching: trash), findsNothing);
    expect(find.descendant(of: current, matching: find.byTooltip('停止生成')).hitTestable(), findsOneWidget);
    await tester.tap(find.descendant(of: old, matching: trash));
    await tester.pump();
    await tester.pump();
    expect(old, findsNothing);
    expect(tasks[1].deletedAt, isNotNull);
    expect(tasks.first.deletedAt, isNull);

    tasks[0] = _task('new', status: TaskStatus.running, outputs: [_asset('a1')]);
    store.refresh(taskId: 'new');
    await tester.pump();
    await tester.pump();
    expect(_thumbnail('new', 'a1', 0), findsOneWidget);
    expect(find.descendant(of: current, matching: trash), findsNothing);
    tasks[0] = _task('new', outputs: [_asset('a1')]);
    store.refresh(taskId: 'new');
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: current, matching: trash));
    await tester.pumpAndSettle();
    expect(current, findsNothing);
    expect(tasks.first.deletedAt, isNotNull);
    expect(scroll.offset, 0);
    expect(find.byType(Card).evaluate().length, lessThan(10));
    expect(store.fullReads, 1);
    store.refresh();
    await tester.pumpAndSettle();
    expect(store.fullReads, 2);
  });

  testWidgets('2000 条连续搜索只建一次索引，批量删除失败保留选择，可重试并分组刷新', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.reset);
    final params = _CountingParams();
    final tasks = [for (var i = 0; i < 2000; i++) _task('t$i', prompt: '山 $i', params: params)];
    await _pump(tester, tasks: tasks);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    final search = find.byType(TextField);
    await tester.enterText(search, '无结果');
    await tester.pump(const Duration(milliseconds: 100));
    expect(params.serializations, 0);
    await tester.enterText(search, '山 1999');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('1 个任务'), findsOneWidget);
    expect(params.serializations, 2000);
    await tester.enterText(search, 'PNG');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('2000 个任务'), findsOneWidget);
    await tester.tap(find.byTooltip('选择任务').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选当前结果'));
    await tester.pumpAndSettle();
    expect(params.serializations, 2000);
    Future<void> trash() async {
      await tester.tap(find.byTooltip('批量操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移入回收站'));
      await tester.pumpAndSettle();
    }
    store.failUpdate = true;
    await trash();
    expect(find.text('请先停止任务'), findsOneWidget);
    expect(find.text('已选择 2000 项'), findsOneWidget);
    expect(tasks.every((t) => t.deletedAt == null), isTrue);
    store.failUpdate = false;
    await trash();
    expect(tasks.every((t) => t.deletedAt != null), isTrue);
    expect(find.byType(Card), findsNothing);
    expect(store.fullReads, 1);
    expect(store.groupedReads, 1);
    expect(store.reads, isEmpty);
  });

  testWidgets('无关任务集合不重读详情，同一轮多次通知合并读取', (tester) async {
    await _pump(tester, tasks: [_task('a', prompt: '当前详情'), _task('b'), _task('c')]);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    await tester.tap(find.text('当前详情'));
    await tester.pumpAndSettle();
    expect(store.reads, ['a']);
    store.refresh(taskId: 'b');
    store.refresh(taskId: 'c');
    await tester.pumpAndSettle();
    expect(store.groupedReads, 1);
    expect(store.reads, ['a']);
    store.refreshTasks({'b', 'a'});
    await tester.pumpAndSettle();
    expect(store.reads, ['a', 'a']);
    expect(store.fullReads, 1);
  });

  testWidgets('两项生成中只有匹配的预览重建，更新和清除不触发查询', (tester) async {
    _tallView(tester);
    await BackgroundTasks.init();
    addTearDown(() {
      BackgroundTasks.previews.clear();
      FlutterForegroundTask.resetStatic();
    });
    final dispatch = FlutterForegroundTask.dataCallbacks.single;
    final png = await tester.runAsync(() => File('${root.path}/${_asset('a1').path}').readAsBytes());
    await _pump(tester, settle: false, tasks: [
      _task('a', prompt: '预览一', status: TaskStatus.running),
      _task('b', prompt: '预览二', status: TaskStatus.running),
    ]);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    final first = find.byKey(const ValueKey('task-a-card'));
    final second = find.byKey(const ValueKey('task-b-card'));
    final original = tester.widget<Card>(first);
    final placeholder = find.descendant(of: second, matching: find.byIcon(Icons.hourglass_top));
    final icon = tester.widget<Icon>(placeholder);
    dispatch({'type': 'preview', 'taskId': 'a', 'bytes': png!});
    await tester.pump();
    await tester.pump();
    expect(find.descendant(of: first, matching: find.byType(Image)), findsOneWidget);
    expect(tester.widget<Card>(first), same(original));
    expect(tester.widget<Icon>(placeholder), same(icon));
    await tester.tap(find.text('预览一'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('临时预览'), findsOneWidget);
    dispatch({'type': 'preview', 'taskId': 'a', 'bytes': null});
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('临时预览'), findsNothing);
    expect(store.fullReads, 1);
    expect(store.reads, ['a']);
  });

  testWidgets('相同字节请求合并，失败后可重读，超过缓存上限淘汰旧图', (tester) async {
    final store = _SvgStore();
    Future<void> show(String id) async {
      final asset = ImageAsset(id: id, hash: id, path: 'assets/$id.svg', mime: 'image/svg+xml', bytes: 1);
      await tester.pumpWidget(MaterialApp(home: Row(children: [
        for (var i = 0; i < 2; i++) StudioImage(store: store, asset: asset),
      ])));
      await tester.pump();
    }
    await show('fail');
    expect(store.readsOfAsset, 1);
    expect(find.byIcon(Icons.broken_image_outlined), findsNWidgets(2));
    await show('ok');
    await show('fail');
    expect(store.readsOfAsset, 3);
    await show('ok');
    expect(store.readsOfAsset, 3);
    for (var i = 0; i < 64; i++) {
      await show('item-$i');
    }
    await show('ok');
    expect(store.readsOfAsset, 68);
    await tester.pumpAndSettle();
  });

  testWidgets('缩略图按像素尺寸解码，定位失败时仍能关闭并重新打开灯箱', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final task = _task('test', outputs: [_asset('a1')]);
    final store = _FakeStore([task], root);
    final output = generatedOutputs([task]).single;
    final scope = Object();
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
        GestureDetector(
          onTap: () => openOutputPreview(context, store,
              outputs: [output], initial: output, heroScope: scope,
              prepareReturn: (_) async => throw StateError('目标已卸载'),
              showActions: (_, _, _) async {}),
          child: SizedBox(width: 100, height: 112, child: previewThumbnail(store, output.asset)),
        )))));
    final thumbnail = tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(thumbnail.width, 256);
    expect(thumbnail.height, 256);
    expect(thumbnail.policy, ResizeImagePolicy.fit);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byType(StudioImage));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.tap(find.byTooltip('关闭预览'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
    }
  });

  testWidgets('窄屏历史卡片使用图标操作，恢复与永久删除保留原行为', (tester) async {
    tester.view.physicalSize = const Size(320, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final tasks = [_task('a', outputs: [_asset('a1')])];
    await _pump(tester, tasks: tasks);
    final card = find.byType(Card);
    for (final label in ['复用配置', '编辑输出', '重试生成', '移入回收站']) {
      final button = find.descendant(of: card, matching: find.byWidgetPredicate((widget) => widget is IconButton && widget.tooltip == label));
      expect(button, findsOneWidget);
      expect(tester.getSize(button).width, greaterThanOrEqualTo(48));
    }
    expect(tester.getTopLeft(find.byTooltip('复用配置')).dy, tester.getTopLeft(find.byTooltip('任务操作')).dy);
    expect(find.descendant(of: card, matching: find.byType(TextButton)), findsNothing);
    await tester.longPress(find.byTooltip('复用配置'));
    await tester.pumpAndSettle();
    expect(find.text('复用配置'), findsOneWidget);
    await tester.tap(find.byTooltip('移入回收站'));
    await tester.pumpAndSettle();
    expect(tasks.single.deletedAt, isNotNull);
    await tester.tap(find.byTooltip('回收站'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('恢复记录'));
    await tester.pumpAndSettle();
    expect(tasks.single.deletedAt, isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('移入回收站'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回收站'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('永久删除'));
    await tester.pumpAndSettle();
    expect(tasks, hasLength(1));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tasks, hasLength(1));
    await tester.tap(find.byTooltip('永久删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('永久删除').last);
    await tester.pumpAndSettle();
    expect(tasks, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史复用与重试按原任务执行，批量收藏后移入回收站', (tester) async {
    final tasks = [_task('a', prompt: '山'), _task('b', prompt: '海')];
    final harness = await _pump(tester, tasks: tasks);
    await tester.tap(find.byTooltip('复用配置').first);
    expect(harness.reused.single.taskId, 'a');
    await tester.tap(find.byTooltip('重试生成').first);
    await tester.pumpAndSettle();
    expect(harness.retried, isEmpty);
    await tester.tap(find.text('重新生成'));
    await tester.pumpAndSettle();
    expect(harness.retried, ['a']);
    await tester.tap(find.byTooltip('选择任务').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选当前结果'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量收藏'));
    await tester.pumpAndSettle();
    expect(tasks.every((task) => task.favorite), isTrue);
    await tester.tap(find.byTooltip('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移入回收站'));
    await tester.pumpAndSettle();
    expect(tasks.every((task) => task.deletedAt != null), isTrue);
    expect(find.byType(Card), findsNothing);
    await tester.tap(find.byTooltip('回收站'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择任务').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选当前结果'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('永久删除'));
    await tester.pumpAndSettle();
    expect(tasks, hasLength(2));
    await tester.tap(find.text('永久删除').last);
    await tester.pumpAndSettle();
    expect(tasks, isEmpty);
    expect(find.textContaining('回收站为空'), findsOneWidget);
  });
  testWidgets('输出减少后详情同步当前页与图片操作', (tester) async {
    _tallView(tester);
    final tasks = [_task('t1', outputs: [_asset('a1'), _asset('a2'), _asset('a3')])];
    await _pump(tester, tasks: tasks);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store;
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    tasks[0] = _task('t1', outputs: [_asset('a1'), _asset('a2')]);
    store.refresh();
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    final pager = tester.widget<PageView>(find.byType(PageView));
    expect(pager.controller!.page, 2);
    expect(tester.takeException(), isNull);
  });
  testWidgets('详情保留循环，灯箱到筛选范围首尾停止，详情操作跟随返回页', (tester) async {
    _tallView(tester);
    final harness = await _pump(tester, tasks: [_task('t1', outputs: [_asset('a1'), _asset('a2'), _asset('a3')])]);
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    final viewer = find.ancestor(of: find.byType(InteractiveViewer), matching: find.byType(Scaffold));
    Finder viewerItem(Finder finder) => find.descendant(of: viewer, matching: finder);
    Future<void> turn(String label, String counter, {bool fullscreen = false}) async {
      await tester.tap(fullscreen ? viewerItem(find.byTooltip(label)) : find.byTooltip(label));
      await tester.pumpAndSettle();
      expect(fullscreen ? viewerItem(find.text(counter)) : find.text(counter), findsOneWidget);
    }
    await turn('上一张', '3/3');
    tester.view.physicalSize = const Size(1200, 1000);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    final imageArea = tester.getRect(find.byType(PageView));
    expect(tester.getTopLeft(find.text('一只猫')).dx, greaterThan(imageArea.right));
    tester.view.physicalSize = const Size(800, 1400);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    await turn('下一张', '1/3');
    await tester.fling(find.byType(PageView), const Offset(300, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(PageView), matching: find.byType(Image)).first);
    await tester.pumpAndSettle();
    final pages = viewerItem(find.byType(PageView));
    await tester.fling(pages, const Offset(300, 0), 1000);
    await tester.pumpAndSettle();
    expect(viewerItem(find.text('1/3')), findsOneWidget);
    await turn('下一张', '2/3', fullscreen: true);
    await turn('下一张', '3/3', fullscreen: true);
    await tester.fling(pages, const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    expect(viewerItem(find.text('3/3')), findsOneWidget);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    await tester.tap(find.text('作为参考图'));
    await tester.pumpAndSettle();
    expect(harness.reused.single.parentAssetId, 'a3');
    expect(tester.takeException(), isNull);
  });

  testWidgets('全屏放大后拖动不翻页，还原后恢复翻页，切图重置缩放', (tester) async {
    await _pump(tester, tasks: [_task('t1', outputs: [_asset('a1'), _asset('a2')])]);
    await tester.tap(find.descendant(of: find.byType(Card), matching: find.byType(Image)).first);
    await tester.pumpAndSettle();
    InteractiveViewer image() => tester.widget<InteractiveViewer>(find.byType(InteractiveViewer).first);
    Future<void> doubleTap() async {
      final center = tester.getCenter(find.byType(InteractiveViewer).first);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
    }
    await doubleTap();
    expect(image().transformationController!.value.getMaxScaleOnAxis(), 3);
    final before = image().transformationController!.value.clone();
    await tester.drag(find.byType(InteractiveViewer).first, const Offset(-200, 40));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    expect(image().transformationController!.value, isNot(before));
    await doubleTap();
    expect(image().transformationController!.value.getMaxScaleOnAxis(), 1);
    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await doubleTap();
    await tester.tap(find.byTooltip('上一张'));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    expect(image().transformationController!.value.getMaxScaleOnAxis(), 1);

    final center = tester.getCenter(find.byType(InteractiveViewer).first);
    final first = await tester.startGesture(center - const Offset(40, 0), pointer: 1);
    final second = await tester.startGesture(center + const Offset(40, 0), pointer: 2);
    await tester.pump();
    await first.moveBy(const Offset(-60, 0));
    await second.moveBy(const Offset(60, 0));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    expect(image().transformationController!.value.getMaxScaleOnAxis(), greaterThan(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('单图不显示翻页控件，输出数量变化后仍可循环', (tester) async {
    _tallView(tester);
    final tasks = [_task('t1', outputs: [_asset('a1')])];
    await _pump(tester, tasks: tasks);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store;
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('上一张'), findsNothing);
    await tester.tap(find.descendant(of: find.byType(PageView), matching: find.byType(Image)).first);
    await tester.pumpAndSettle();
    expect(find.byTooltip('下一张'), findsNothing);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    tasks[0] = _task('t1', outputs: [_asset('a1'), _asset('a2')]);
    store.refresh();
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byTooltip('上一张'));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    tasks[0] = _task('t1', outputs: [_asset('a1')]);
    store.refresh();
    await tester.pumpAndSettle();
    expect(find.byTooltip('下一张'), findsNothing);
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏详情和操作菜单共享导出偏好，切换不触发保存或关闭菜单', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    const channel = MethodChannel('image_gen/media');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (_) async { calls++; return true; });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await _decodeSamples(tester, root, ['mist']);
    await _pump(tester, root: root, recordFrames: true, tasks: [
      _task('t1', outputs: [_asset('mist')]),
    ]);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store as _FakeStore;
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    final toggle = find.widgetWithText(SwitchListTile, '移除 C2PA 元数据');
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await _saveFrame(tester, 'export-detail');
    await tester.tap(find.descendant(of: toggle, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(store.settings['imageExport'], {'removeC2pa': false});
    await tester.longPress(find.byType(PageView));
    await tester.pumpAndSettle();
    final sheet = find.byKey(const ValueKey('generated-image-actions'));
    final option = find.descendant(of: sheet, matching: toggle);
    expect(tester.widget<SwitchListTile>(option).value, isFalse);
    await _saveFrame(tester, 'export-menu');
    await tester.tap(find.descendant(of: option, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(sheet, findsOneWidget);
    expect(tester.widget<SwitchListTile>(option).value, isTrue);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(calls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存当前输出时禁用重复点击，完成后显示成功反馈', (tester) async {
    _tallView(tester);
    final result = Completer<bool>();
    var calls = 0;
    const channel = MethodChannel('image_gen/media');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      expect(call.arguments['path'], endsWith('/assets/${_hash('a2')}.png'));
      return result.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await _pump(tester, root: root, tasks: [_task('t1', outputs: [_asset('a1'), _asset('a2')])]);
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到设备'));
    await tester.pump();
    expect(calls, 1);
    final button = find.widgetWithText(TextButton, '正在保存…');
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    await tester.tap(button);
    await tester.pump();
    expect(calls, 1);
    result.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('图片已保存'), findsOneWidget);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '保存到设备')).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('gallery_page_test_');
    final assets = Directory('${root.path}/assets');
    await assets.create();
    // 编辑输出需要真实 PNG 才能进入编辑器画布。
    await File('${assets.path}/${_hash('a1')}.png').writeAsBytes(await encodeMask(40, 30, const Rect.fromLTRB(.4, .4, .6, .6)));
    await File('${root.path}/${_asset('a1').path}').copy('${root.path}/${_asset('a2').path}');
    await _paintSample(root, 'mist', const Color(0xff365c66), const Size(640, 440));
    await _paintSample(root, 'ember', const Color(0xffa14c45), const Size(450, 640));
    await _paintSample(root, 'tide', const Color(0xff446d75), const Size(640, 380));
    await _paintSample(root, 'fern', const Color(0xff567346), const Size(520, 620));
    if (_evidenceDir case final directory?) {
      await Directory(directory).create(recursive: true);
      await (FontLoader('MaterialIcons')
        ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
      if (_evidenceFont case final font?) {
        await (FontLoader('Evidence')
          ..addFont(File(font).readAsBytes().then(ByteData.sublistView)))
          .load();
      }
    }
  });

  tearDownAll(() => root.delete(recursive: true));

  testWidgets('回收站图标打开独立页面且可以返回作品', (tester) async {
    await _pump(tester, tasks: [_task('t1')]);
    final store = tester.widget<GalleryPage>(find.byType(GalleryPage)).store;
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('管理分类'), findsNothing);
    await tester.tap(find.byTooltip('回收站'));
    await tester.pumpAndSettle();
    expect(find.text('回收站为空，删除的作品会保留 15 天'), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);
    await tester.tap(find.text('网格'));
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '网格')).selected, isTrue);
    expect(await store.readGalleryLayout(), 'history');
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('作品'), findsOneWidget);
    expect(find.text('一只猫'), findsOneWidget);
  });
  testWidgets('桌面纯图网格用唯一的滚动条拖动，筛到短内容后消失', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 760);
    addTearDown(tester.view.reset);
    await _pump(
      tester,
      platform: TargetPlatform.macOS,
      root: root,
      tasks: List.generate(
        120,
        (i) => _task(
          'grid-$i',
          prompt: i == 0 ? '唯一匹配' : '图片 $i',
          outputs: [_asset('a1')],
        ),
      ),
    );
    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pumpAndSettle();

    final grid = find.byType(GridView);
    final bar = find.ancestor(of: grid, matching: find.byType(RawScrollbar));
    expect(bar, findsOneWidget);
    expect(
      find.descendant(
        of: grid,
        matching: find.byWidgetPredicate(
          (widget) => widget is RawScrollbar || widget is Scrollbar,
        ),
      ),
      findsNothing,
    );
    final position = tester.widget<GridView>(grid).controller!.position;
    final start = tester.getTopRight(bar) + const Offset(-8, 24);
    await tester.dragFrom(
      start,
      const Offset(0, 220),
      kind: ui.PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(position.viewportDimension));
    expect(find.textContaining('已选择'), findsNothing);

    await tester.enterText(find.byType(TextField), '唯一匹配');
    await tester.pumpAndSettle();
    expect(position.maxScrollExtent, 0);
    expect(position.pixels, 0);
    expect(find.byType(Image), findsOneWidget);
    await tester.dragFrom(
      start,
      const Offset(0, 30),
      kind: ui.PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(position.pixels, 0);
  });

  testWidgets('纯图模式展示每个任务的全部输出', (tester) async {
    await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a2')]),
        _task('t2', prompt: '海边', outputs: [_asset('a3')]),
      ],
    );
    expect(find.byType(Image), findsNWidgets(2)); // 列表模式每任务只显示首图

    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pump();

    expect(find.byType(Image), findsNWidgets(3));
    expect(find.byTooltip('显示任务信息'), findsOneWidget);
    expect(find.text('一只猫'), findsNothing);
    expect(find.text('海边'), findsNothing);
  });

  testWidgets('纯图模式没有图片时提示切换任务模式', (tester) async {
    await _pump(
      tester,
      tasks: [_task('t1', status: TaskStatus.running)],
      settle: false,
    );

    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pump();

    expect(find.text('任务尚无图片，请切换任务模式查看进度'), findsOneWidget);
    expect(find.byType(GridView), findsNothing);
  });

  testWidgets('搜索按提示词或供应商过滤作品', (tester) async {
    await _pump(
      tester,
      tasks: [
        _task('t1', prompt: '雪山'),
        _task('t2', prompt: '海边'),
      ],
    );
    expect(find.byType(Card), findsNWidgets(2));

    await tester.enterText(find.byType(TextField), '雪山');
    await tester.pump();
    expect(find.descendant(of: find.byType(Card), matching: find.text('雪山')), findsOneWidget);
    expect(find.text('海边'), findsNothing);

    await tester.enterText(find.byType(TextField), '示例供应商');
    await tester.pump();
    expect(find.byType(Card), findsNWidgets(2));

    await tester.enterText(find.byType(TextField), '不存在的词');
    await tester.pump();
    expect(find.byType(Card), findsNothing);
  });

  testWidgets('详情页取消运行中的任务', (tester) async {
    final harness = await _pump(
      tester,
      tasks: [_task('t1', status: TaskStatus.running)],
      settle: false,
    );

    await tester.tap(find.text('一只猫'));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('取消任务'));
    await tester.pump();
    await tester.pump();

    expect(harness.cancelled, ['t1']);
  });

  testWidgets('详情页确认后原位重试并可复用参数', (tester) async {
    final harness = await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1')]),
      ],
    );

    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('原位重试'));
    await tester.pumpAndSettle();
    expect(find.text('重新生成？'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '重新生成'));
    await tester.pumpAndSettle();
    expect(harness.retried, ['t1']);

    await tester.tap(find.text('复用参数'));
    await tester.pumpAndSettle();

    expect(harness.reused, hasLength(1));
    expect(harness.reused.single.prompt, '一只猫');
    expect(find.text('作品'), findsOneWidget); // 已返回作品页
  });

  testWidgets('小屏纯图网格不溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a2'), _asset('a3')]),
      ],
    );
    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pump();

    expect(find.byType(GridView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('纯图模式点击第二张直接定位到该输出', (tester) async {
    await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a1'), _asset('a3')]),
      ],
    );
    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pump();

    await tester.tap(find.byType(Image).at(1));
    await tester.pumpAndSettle();

    expect(find.text('2/3'), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
  });

  testWidgets('瀑布流从首图跨轮翻到远处末图，关闭准确返回非等高缩略图', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 730);
    addTearDown(tester.view.reset);
    await _decodeSamples(tester, root, ['mist', 'ember']);
    final portrait = ImageAsset.fromJson({..._asset('ember').toJson(), 'width': 450, 'height': 640});
    await _pump(tester, root: root, tasks: [
      _task('first', outputs: [_asset('mist')]),
      _task('last', outputs: [for (var i = 0; i < 13; i++) i.isEven ? portrait : _asset('mist')]),
    ]);
    await tester.tap(find.text('瀑布流'));
    await tester.pumpAndSettle();
    final end = _thumbnail('last', 'ember', 12);
    expect(end, findsNothing);
    await tester.tap(_thumbnail('first', 'mist', 0));
    await tester.pumpAndSettle();
    for (var i = 1; i < 14; i++) {
      await tester.tap(find.byTooltip('下一张'));
      await tester.pumpAndSettle();
    }
    expect(find.text('14/14'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(end.hitTestable(), findsOneWidget);
    expect(tester.getSize(end).height, greaterThan(tester.getSize(end).width));
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史灯箱按筛选和轮内顺序双向翻图，系统返回飞向跨屏末图', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 760);
    addTearDown(tester.view.reset);
    await _decodeSamples(tester, root, ['mist', 'ember', 'tide', 'fern']);
    await _pump(tester, root: root, recordFrames: true, tasks: [
      _task('coast', prompt: '样本 · 雾海', outputs: [_asset('mist'), _asset('ember')], references: [_asset('a1')]),
      _task('excluded', prompt: '筛选外的任务', outputs: [_asset('a1')]),
      for (var i = 0; i < 35; i++) _task('empty-$i', prompt: '样本 · 无输出 $i'),
      _task('ridge', prompt: '样本 · 林色', outputs: [_asset('tide'), _asset('fern')]),
    ]);
    await tester.enterText(find.byType(TextField), '样本');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final original = _thumbnail('coast', 'mist', 0);
    final origin = tester.getRect(original);
    await _saveFrame(tester, '01-history');

    await tester.tap(original);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 105));
    final opening = _flight('coast', 'mist', 0);
    expect(opening, findsOneWidget);
    expect(tester.getRect(opening).width, inExclusiveRange(origin.width, 390));
    await _saveFrame(tester, '02-open-mid');
    await tester.pumpAndSettle();
    expect(find.text('1/4'), findsOneWidget);

    final photo = find.byType(InteractiveViewer);
    Future<void> swipe(double dx, String page) async {
      await tester.fling(photo, Offset(dx, 0), 850);
      await tester.pumpAndSettle();
      expect(find.text(page), findsOneWidget);
    }
    await swipe(-190, '2/4');
    await swipe(-190, '3/4');
    await swipe(190, '2/4');
    await swipe(-190, '3/4');
    await swipe(-190, '4/4');
    await swipe(-190, '4/4');

    final card = find.byKey(const ValueKey('task-ridge-card'));
    expect(card, findsNothing); // 远处目标尚未被懒加载
    await tester.binding.handlePopRoute();
    final closing = _flight('ridge', 'fern', 1);
    for (var i = 0; i < 6 && closing.evaluate().isEmpty; i++) {
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 95));
    expect(closing, findsOneWidget);
    final landed = find.descendant(of: card, matching: _thumbnail('ridge', 'fern', 1));
    final end = tester.getRect(landed);
    final midway = tester.getRect(closing);
    expect(midway.width, inExclusiveRange(end.width, 390));
    expect(_flight('coast', 'mist', 0), findsNothing);
    await _saveFrame(tester, '03-cross-screen-close-mid');
    await tester.pumpAndSettle();
    expect(card.hitTestable(), findsOneWidget);
    expect(tester.getBottomRight(card).dy, greaterThan(700));
    expect(landed.hitTestable(), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('2/2')), findsOneWidget);
    expect(find.text('样本'), findsOneWidget); // 筛选和视图保持不变
    expect(find.byType(GridView), findsNothing);
    await _saveFrame(tester, '04-history-landed');
    final scroll = tester.widget<RawScrollbar>(find.byType(RawScrollbar)).controller!;
    expect(scroll.position.minScrollExtent, lessThan(-1000));
    await tester.drag(landed, const Offset(0, 210));
    await tester.pumpAndSettle();
    expect(scroll.offset, lessThan(0)); // 新锚点上方的历史仍可浏览
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: card, matching: find.byTooltip('移入回收站')));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(find.byKey(const ValueKey('task-empty-34-card')).hitTestable(), findsOneWidget);
    expect(original, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('纯图菜单和灯箱长按操作使用当前输出，跨屏缩回网格可长按多选', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 760);
    addTearDown(tester.view.reset);
    const save = MethodChannel('image_gen/media');
    const share = MethodChannel('dev.fluttercommunity.plus/share');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final savedPaths = <String>[];
    final sharedPaths = <String>[];
    messenger.setMockMethodCallHandler(save, (call) async {
      expect(call.method, 'saveToGallery');
      savedPaths.add(call.arguments['path'] as String);
      return true;
    });
    messenger.setMockMethodCallHandler(share, (call) async {
      expect(call.method, 'share');
      sharedPaths.addAll((call.arguments['paths'] as List).cast<String>());
      return '';
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(save, null);
      messenger.setMockMethodCallHandler(share, null);
    });
    await _decodeSamples(tester, root, ['mist', 'ember', 'tide', 'fern']);
    await _pump(tester, root: root, recordFrames: true, tasks: [
      _task('coast', prompt: '样本 · 雾海', outputs: [_asset('mist'), _asset('ember')]),
      _task('ridge', prompt: '样本 · 林色', outputs: [
        for (var i = 0; i < 21; i++) _asset('tide'),
        _asset('fern'),
      ]),
    ]);
    await tester.tap(find.byTooltip('纯图模式'));
    await tester.pumpAndSettle();

    final second = _thumbnail('coast', 'ember', 1);
    await tester.tap(find.descendant(
      of: find.byKey(const ValueKey('task-coast-1')),
      matching: find.byTooltip('图片操作'),
    ));
    await tester.pumpAndSettle();
    final sheet = find.byKey(const ValueKey('generated-image-actions'));
    expect(find.descendant(of: sheet, matching: find.text('第 2 张 · 共 2 张')), findsOneWidget);
    expect(find.text('分享图片'), findsOneWidget);
    await _saveFrame(tester, '05-grid-thumbnail-menu');
    await tester.tap(find.text('保存到设备'));
    await tester.pumpAndSettle();
    expect(savedPaths.single, endsWith('/${_asset('ember').path}'));
    expect(find.text('图片已保存'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(find.text('2/24'), findsOneWidget);
    final viewer = find.byType(InteractiveViewer);
    await tester.fling(viewer, const Offset(-190, 0), 850);
    await tester.pumpAndSettle();
    expect(find.text('3/24'), findsOneWidget);
    await tester.longPress(viewer);
    await tester.pumpAndSettle();
    expect(find.descendant(of: sheet, matching: find.text('第 1 张 · 共 22 张')), findsOneWidget);
    await _saveFrame(tester, '06-lightbox-menu');
    await tester.tap(find.text('分享图片'));
    await tester.pumpAndSettle();
    expect(sharedPaths.single, endsWith('/${_asset('tide').path}'));
    for (var page = 4; page <= 24; page++) {
      await tester.tap(find.byTooltip('下一张'));
      await tester.pumpAndSettle();
      expect(find.text('$page/24'), findsOneWidget);
    }

    final targetCard = find.byKey(const ValueKey('task-ridge-21'));
    expect(targetCard, findsNothing);
    await tester.tap(find.byTooltip('关闭预览'));
    final closing = _flight('ridge', 'fern', 21);
    for (var i = 0; i < 6 && closing.evaluate().isEmpty; i++) {
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 95));
    expect(closing, findsOneWidget);
    await _saveFrame(tester, '07-grid-close-mid');
    await tester.pumpAndSettle();
    expect(targetCard.hitTestable(), findsOneWidget);
    expect(find.byType(GridView), findsOneWidget);

    await tester.longPress(_thumbnail('ridge', 'fern', 21));
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 项'), findsOneWidget);
    expect(find.byTooltip('批量操作'), findsOneWidget);
    await tester.tap(_thumbnail('ridge', 'fern', 21));
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 项'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('iOS 边缘返回由正在查看的图片飞回历史缩略图', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 760);
    addTearDown(tester.view.reset);
    await _decodeSamples(tester, root, ['mist', 'ember']);
    await _pump(tester, root: root, platform: TargetPlatform.iOS, tasks: [
      _task('coast', outputs: [_asset('mist'), _asset('ember')]),
    ]);
    await tester.tap(_thumbnail('coast', 'mist', 0));
    await tester.pumpAndSettle();
    await tester.fling(find.byType(InteractiveViewer), const Offset(-190, 0), 850);
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    final photo = find.byType(InteractiveViewer);
    await tester.tap(photo);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(photo);
    await tester.pumpAndSettle();
    expect(tester.widget<InteractiveViewer>(photo).transformationController!.value.getMaxScaleOnAxis(), 3);
    await tester.flingFrom(const Offset(8, 420), const Offset(175, 0), 880);
    await tester.pumpAndSettle();
    expect(find.byTooltip('关闭预览'), findsNothing);
    final second = _thumbnail('coast', 'ember', 1);
    expect(second.hitTestable(), findsOneWidget);
    await tester.tap(second);
    await tester.pumpAndSettle();
    await tester.fling(find.byType(InteractiveViewer), const Offset(190, 0), 850);
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(_thumbnail('coast', 'mist', 0).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情用按钮和滑动连续浏览多个输出', (tester) async {
    _tallView(tester);
    await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a2'), _asset('a3')]),
      ],
    );
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);

    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);

    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);

    await tester.tap(find.byTooltip('上一张'));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
  });

  testWidgets('详情从当前输出进入灯箱，跨轮后回到对应任务和输出', (tester) async {
    _tallView(tester);
    await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a2'), _asset('a3')]),
        _task('t2', prompt: '海边', outputs: [_asset('b1'), _asset('b2')]),
      ],
    );
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();

    await tester.tap(
      find
          .descendant(of: find.byType(PageView), matching: find.byType(Image))
          .first,
    );
    await tester.pumpAndSettle();

    final viewer = find.byType(Scaffold).last;
    expect(
      find.descendant(of: viewer, matching: find.text('2/5')),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: viewer, matching: find.byTooltip('下一张')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: viewer, matching: find.text('3/5')),
      findsOneWidget,
    );

    await tester.tap(find.descendant(of: viewer, matching: find.byTooltip('下一张')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: viewer, matching: find.text('4/5')), findsOneWidget);
    await tester.tap(find.descendant(of: viewer, matching: find.byTooltip('下一张')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: viewer, matching: find.text('5/5')), findsOneWidget);

    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.text('海边'), findsOneWidget);
    expect(find.text('2/2'), findsOneWidget);
    expect(find.byType(PageView), findsOneWidget);
  });

  testWidgets('编辑输出后带蒙版与来源信息回到创作', (tester) async {
    _tallView(tester);
    final harness = await _pump(
      tester,
      tasks: [
        _task('t1', outputs: [_asset('a1'), _asset('a2')]),
      ],
      root: root,
    );
    await tester.tap(find.text('一只猫'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('编辑这张'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    for (var i = 0; i < 10; i++) {
      if (find.byKey(const ValueKey('editorCanvas')).evaluate().isNotEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('editorCanvas')), findsOneWidget);

    final center = tester.getCenter(
      find.byKey(const ValueKey('editorCanvas')),
    );
    await tester.dragFrom(center + const Offset(-30, -20), const Offset(60, 40));
    await tester.pump();

    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('editorSave')));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();

    expect(harness.reused, hasLength(1));
    final input = harness.reused.single;
    expect(input.mask, isNotNull);
    expect(input.markup, isNull);
    expect(input.references.single.id, 'a1');
    expect(input.parentTaskId, 't1');
    expect(input.parentAssetId, 'a1');
    expect(find.text('作品'), findsOneWidget);
  });
}
