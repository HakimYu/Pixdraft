import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:image_gen/data/studio_store.dart';
import 'package:image_gen/main.dart';
import 'package:image_gen/platform/background_tasks.dart';
import 'package:image_gen/models/models.dart';
import 'package:image_gen/features/updates/app_updates.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sqflite/sqflite.dart';

class _UnusedDatabase implements Database {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NavigationStore extends StudioStore {
  _NavigationStore({this.theme, this.gallery}) : super(_UnusedDatabase(), Directory.systemTemp);
  final String? theme;
  Map<String, dynamic>? gallery;
  Map<String, dynamic> _updates = {'automaticCheck': false};
  @override
  Future<Map<String, dynamic>?> setting(String key) async => switch (key) {
    'appearance' => {'theme': theme},
    'gallery' => gallery,
    updateSettingsKey => _updates,
    _ => null,
  };
  @override
  Future<void> saveSetting(String key, Map<String, dynamic> value) async {
    if (key == 'gallery') gallery = value;
    if (key == updateSettingsKey) _updates = value;
  }
  @override
  Future<List<ProviderConfig>> providers() async => [];
  @override
  Future<List<StudioTask>> tasks() async => [];
  @override
  Future<List<Map<String, Object?>>> categories() async => [];
}

class _HistoryStore extends _NavigationStore {
  final history = <String, StudioTask>{};
  int fullReads = 0, providerReads = 0;
  final reads = <String>[];

  @override
  Future<({Map<String, dynamic>? draft, String? revision})> readDraft() async =>
      (draft: null, revision: null);

  @override
  Future<void> saveDraft(Map<String, dynamic> draft, String? revision) async {}

  @override
  Future<List<ProviderConfig>> providers() async {
    providerReads++;
    return [];
  }

  @override
  Future<List<StudioTask>> tasks() async {
    fullReads++;
    return history.values.toList();
  }

  @override
  Future<StudioTask?> task(String id) async {
    reads.add(id);
    return history[id];
  }

  @override
  Future<void> updateTask(String id, Map<String, Object?> changes) async {
    final old = history[id]!;
    history[id] = StudioTask(input: old.input, status: old.status,
        createdAt: old.createdAt, deletedAt: DateTime.parse(changes['deleted_at'] as String));
    refresh(taskId: id);
  }
}

void main() {
  setUp(() => PackageInfo.setMockInitialValues(
    appName: 'Pixdraft', packageName: 'com.dinosaur.imagegen', version: '1.0.0',
    buildNumber: '2', buildSignature: '',
  ));
  testWidgets('应用入口隔离预览，生成中可搜索、移走旧作并增量显示派生作品', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = _HistoryStore();
    await BackgroundTasks.init();
    final dispatch = FlutterForegroundTask.dataCallbacks.single;
    addTearDown(() {
      BackgroundTasks.previews.clear();
      FlutterForegroundTask.resetStatic();
      store.dispose();
    });
    StudioTask item(String id, {TaskStatus status = TaskStatus.done}) => StudioTask(
      input: GenerationInput(
        taskId: id,
        provider: const ProviderConfig(id: 'p', name: '本地', baseUrl: 'https://example.invalid'),
        prompt: id,
        params: const GenerationParams(),
        parentTaskId: id == '派生作品' ? '原作' : null,
      ),
      status: status,
      createdAt: DateTime(2026),
    );
    store.history['原作'] = item('原作', status: TaskStatus.running);
    for (var i = 0; i < 2000; i++) {
      store.history['旧作 $i'] = item('旧作 $i');
    }
    await tester.pumpWidget(ImageStudioApp(store: store));
    Future<void> paint() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }
    await paint();
    expect(find.text('2001 个任务'), findsOneWidget);
    final providerReads = store.providerReads;
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==');
    dispatch({'type': 'preview', 'taskId': '原作', 'bytes': png});
    await paint();
    expect(find.descendant(of: find.byKey(const ValueKey('task-原作-card')),
        matching: find.byType(Image)), findsOneWidget);
    expect(store.reads, isEmpty);
    await tester.tap(find.byTooltip('任务中心'));
    await paint();
    expect(find.text('任务中心'), findsOneWidget);
    final queueCard = find.ancestor(of: find.text('原作'), matching: find.byType(Card));
    expect(queueCard, findsOneWidget);
    expect(BackgroundTasks.previews['原作'], isNotNull);
    expect(find.descendant(of: queueCard, matching: find.byType(Image)), findsOneWidget);
    final card = tester.widget<Card>(queueCard);
    dispatch({'type': 'preview', 'taskId': '原作', 'bytes': null});
    await paint();
    expect(find.descendant(of: queueCard, matching: find.byType(Image)), findsNothing);
    expect(tester.widget<Card>(queueCard), same(card));
    await tester.tap(find.byTooltip('返回作品'));
    await paint();
    final search = find.widgetWithIcon(TextField, Icons.search);
    await tester.enterText(search, '旧作 1999');
    dispatch({'type': 'preview', 'taskId': '原作', 'bytes': null});
    await paint();
    expect(find.text('1 个任务'), findsOneWidget);
    expect(store.reads, isEmpty);
    await tester.tap(find.byTooltip('移入回收站'));
    await paint();
    expect(store.history['旧作 1999']!.deletedAt, isNotNull);
    expect(store.history['原作']!.status, TaskStatus.running);
    await tester.tap(find.byTooltip('清空搜索'));
    store.history['派生作品'] = item('派生作品');
    dispatch({'type': 'changed', 'taskId': '派生作品'});
    await paint();
    expect(find.text('派生作品'), findsOneWidget);
    expect(find.byTooltip('停止生成'), findsOneWidget);
    expect(store.reads, ['旧作 1999', '派生作品']);
    expect(store.fullReads, 1);
    expect(store.providerReads, providerReads);
    dispatch({'type': 'changed'});
    await paint();
    expect(store.fullReads, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('无效偏好回到历史，重启应用和进出任务中心均保留最后选中的视图', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var store = _NavigationStore(gallery: {'layout': 'unknown'});
    await tester.pumpWidget(ImageStudioApp(store: store));
    await tester.pumpAndSettle();
    void expectSelected(String label) {
      expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label)).selected, isTrue);
      expect(find.byKey(const ValueKey('open-composer')), findsOneWidget);
    }
    expectSelected('历史');
    expect(store.gallery, {'layout': 'unknown'});
    for (final label in ['瀑布流', '网格', '历史']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('任务中心'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回作品'));
      await tester.pumpAndSettle();
      expectSelected(label);
      await tester.pumpWidget(const SizedBox.shrink());
      final saved = Map<String, dynamic>.of(store.gallery!);
      store.dispose();
      store = _NavigationStore(gallery: saved);
      await tester.pumpWidget(ImageStudioApp(store: store));
      await tester.pumpAndSettle();
      expectSelected(label);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    store.dispose();
  });

  testWidgets('应用入口不抢占返回键，展开的生图面板先收起', (tester) async {
    final store = _NavigationStore();
    await tester.pumpWidget(ImageStudioApp(store: store));
    await tester.pumpAndSettle();
    expect(find.byType(WithForegroundTask), findsNothing);
    final panel = tester.widget<DraggableScrollableSheet>(find.byKey(const ValueKey('persistent-composer')));
    expect(panel.controller!.size, closeTo(panel.minChildSize, .01));
    await tester.tap(find.byTooltip('展开输入面板'));
    await tester.pumpAndSettle();
    expect(panel.controller!.size, greaterThan(panel.minChildSize + .01));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(panel.controller!.size, closeTo(panel.minChildSize, .01));
    expect(find.byKey(const ValueKey('open-composer')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    store.dispose();
  });
  testWidgets('启动时立即应用已保存的深色主题', (tester) async {
    final store = _NavigationStore(theme: 'dark');
    await tester.pumpWidget(ImageStudioApp(store: store));
    await tester.pumpAndSettle();
    final context = tester.element(find.byKey(const ValueKey('open-composer')));
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(Theme.of(context).scaffoldBackgroundColor, const Color(0xff17171e));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    store.dispose();
  });
  testWidgets('主页展示历史和提示词入口，设置页保留供应商管理', (tester) async {
    final store = _NavigationStore();
    tester.view.physicalSize = const Size(430, 932);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      store.dispose();
    });
    await tester.pumpWidget(ImageStudioApp(store: store));
    await tester.pumpAndSettle();
    expect(tester.widget<MaterialApp>(find.byType(MaterialApp)).title, 'Pixdraft');
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(BottomNavigationBar), findsNothing);
    expect(find.byType(TabBar), findsNothing);
    expect(find.text('写提示词'), findsOneWidget);
    for (final label in ['任务中心', '设置']) {
      expect(find.descendant(of: find.byType(AppBar), matching: find.byTooltip(label)), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('open-composer')), findsOneWidget);
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.text('供应商与模型'), findsOneWidget);
    await tester.ensureVisible(find.text('应用更新'));
    await tester.tap(find.text('应用更新'));
    await tester.pumpAndSettle();
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('1.0.0'), findsOneWidget);
    await tester.tap(find.text('自动选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('指定镜像').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('自动选择'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('关于 Pixdraft'));
    await tester.tap(find.text('关于 Pixdraft'));
    await tester.pumpAndSettle();
    final about = tester.widget<AboutDialog>(find.byType(AboutDialog));
    expect(about.applicationName, 'Pixdraft');
    expect(about.applicationVersion, '1.0.0');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('供应商与模型'));
    await tester.pumpAndSettle();
    expect(find.text('新增供应商'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
