import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderSliver;
import 'error_details.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'generated_image_actions.dart';
import 'image_preview.dart';
import 'masonry_layout.dart';
import 'task_center.dart';

import '../../data/studio_store.dart';
import 'package:file_picker/file_picker.dart';
import '../../data/image_validation.dart';
import '../../platform/background_tasks.dart';
import '../../platform/local_file_picker.dart';
import '../../platform/media.dart';
import '../../models/models.dart';
import '../editor/image_editor_page.dart';
import '../plugins/plugin_tools_page.dart';
import '../../tasks/recover_downloads.dart';

export 'image_preview.dart' show openImagePreview;

const taskLabels = <TaskStatus, String>{
  TaskStatus.queued: '排队中', TaskStatus.running: '生成中',
  TaskStatus.done: '已完成', TaskStatus.error: '失败',
  TaskStatus.partialError: '部分完成', TaskStatus.aborted: '已取消',
  TaskStatus.interrupted: '已中断',
};

enum _Layout {
  history('history', '历史'),
  masonry('masonry', '瀑布流'),
  grid('grid', '网格');

  const _Layout(this.id, this.label);
  final String id, label;
}

Future<void> _moveToTrash(BuildContext context, StudioStore store, Set<String> ids) async {
  final messenger = ScaffoldMessenger.of(context);
  final changes = {'deleted_at': DateTime.now().toUtc().toIso8601String()};
  if (ids.length == 1) {
    await store.updateTask(ids.single, changes);
  } else {
    await store.updateTasks(ids, changes);
  }
  if (!messenger.mounted) return;
  messenger.clearSnackBars();
  messenger.showSnackBar(
    SnackBar(
      content: Text('已将 ${ids.length} 个任务移入回收站'),
      action: SnackBarAction(
        label: '撤销',
        onPressed: () async {
          try {
            await store.updateTasks(ids, {'deleted_at': null});
          } catch (_) {
            if (messenger.mounted) {
              messenger.showSnackBar(const SnackBar(content: Text('无法撤销，请在回收站核对任务状态')));
            }
          }
        },
      ),
    ),
  );
}

class GalleryPage extends StatefulWidget {
  const GalleryPage({
    super.key,
    required this.store,
    required this.reuse,
    required this.retry,
    required this.cancel,
    this.resumeRemote,
    this.trash = false,
    this.title,
    this.headerActions = const [],
    this.composer,
    this.sidebar,
    this.onBackToWorks,
    this.activeCount,
  });
  final VoidCallback? onBackToWorks;
  bool get tasksOpen => onBackToWorks != null;
  final ValueNotifier<int>? activeCount;
  final StudioStore store;
  final bool trash;
  final String? title;
  final List<Widget> headerActions;
  final Widget? composer, sidebar;
  final ValueChanged<GenerationInput> reuse;
  final Future<void> Function(String) retry, cancel;
  final Future<void> Function(String)? resumeRemote;
  @override
  State<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<GalleryPage> {
  List<StudioTask> _tasks = [];
  List<Map<String, Object?>> _categories = [];
  final _selected = <String>{};
  final _batchMenuKey = GlobalKey();
  final _searchController = TextEditingController();
  final _scroll = ScrollController();
  final _heroScope = Object();
  final _resultsViewport = GlobalKey();
  final _returnThumbnail = GlobalKey();
  final _historyCenter = GlobalKey();
  final _historyThumbnails = <String, OutputPosition>{};
  OutputPosition? _returnPosition;
  String? _historyAnchorTask;
  double _historyViewportAnchor = 0;
  static const _scrollGutter = 22.0;
  static const _gridGap = 8.0;
  static const _gridPadding = EdgeInsets.fromLTRB(14, 4, 0, 14);
  String _search = '';
  Timer? _searchTimer;
  final _searchText = <String, String>{};
  Map<String, String> _categoryNames = {};
  List<StudioTask> _visible = [];
  List<GeneratedOutput>? _outputs;
  List<GeneratedOutput> get _images => _outputs ??= generatedOutputs(_visible);
  bool _batchBusy = false;
  TaskStatus? _status;
  String? _category, _error;
  bool _favorites = false, _loading = true;
  _Layout _layout = _Layout.history;
  bool _layoutChosen = false;
  bool get _pure => _layout != _Layout.history;
  MasonryLayout? _masonry;
  bool get _trash => widget.trash;
  Future<void>? _scheduledRead;
  int _readNumber = 0;
  // 每次读取只记录它等待期间已经应用的更新，防止迟到快照覆盖增量（包括永久删除）。
  final _newerIds = <int, Set<String>>{};
  bool _fullReloadRequested = false;
  final _pendingTasks = <String>{};

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_storeChanged);
    if (!_trash) unawaited(_restoreLayout());
    unawaited(_reload());
  }
  @override
  void dispose() {
    widget.store.removeListener(_storeChanged);
    _searchTimer?.cancel();
    _searchController.dispose();
    _scroll.dispose();
    super.dispose();
  }
  void _storeChanged() {
    unawaited(_reload(ids: widget.store.changedTaskIds));
  }

  Future<void> _reload({Set<String>? ids}) {
    if (ids == null) {
      _fullReloadRequested = true;
    } else {
      _pendingTasks.addAll(ids);
    }
    return _scheduledRead ??= Future.microtask(_readGallery);
  }

  Future<void> _readGallery() async {
    // 同一轮通知合并一次查询。恢复快照可能仍在解码，不让它挡住新的单项读写。
    _scheduledRead = null;
    if (!mounted) return;
    final full = _fullReloadRequested || _error != null;
    _fullReloadRequested = false;
    final ids = Set.of(_pendingTasks);
    _pendingTasks.clear();
    final revision = ++_readNumber;
    final newer = _newerIds[revision] = {};
    try {
      final rows = full ? await widget.store.tasks() : await widget.store.tasksByIds(ids);
      final categories = full ? await widget.store.categories() : _categories;
      if (!mounted || !_newerIds.containsKey(revision)) return;
      final List<StudioTask> tasks;
      if (full) {
        tasks = newer.isEmpty ? rows : _merge(rows, newer, _tasks);
        _newerIds.removeWhere((number, _) => number < revision);
      } else {
        ids.removeAll(newer);
        if (ids.isEmpty) return;
        tasks = _merge(_tasks, ids, rows);
        for (final entry in _newerIds.entries) {
          if (entry.key < revision) entry.value.addAll(ids);
        }
      }
      setState(() {
        final anchor = _historyAnchorTask;
        final previous = anchor != null && (full || ids.contains(anchor))
            ? _visible.indexWhere((t) => t.id == anchor)
            : -1;
        _tasks = tasks;
        widget.activeCount?.value = tasks.where((t) => t.deletedAt == null && isActiveTask(t)).length;
        if (full) {
          _categories = categories;
          _categoryNames = {
            for (final c in categories) c['id'] as String: c['name'] as String,
          };
          _searchText.clear();
        } else {
          for (final id in ids) {
            _searchText.remove(id);
          }
        }
        _applyFilters(changed: full ? null : ids);
        if (_selected.isNotEmpty) {
          _selected.retainAll(tasks.where((t) => (t.deletedAt != null) == _trash).map((t) => t.id));
        }
        _loading = false;
        if (full) _error = null;
        // 删除跨轮返回的定位卡片时，保留邻近行作为零点，避免跳回首屏。
        if (previous >= 0) {
          final visible = _visible;
          if (!visible.any((t) => t.id == anchor)) {
            _historyAnchorTask = visible.isEmpty ? null : visible[previous.clamp(0, visible.length - 1)].id;
          }
        }
      });
    } catch (_) {
      if (mounted && _newerIds.containsKey(revision) && (full || !newer.containsAll(ids))) {
        setState(() { _error = '读取作品失败，请重试'; _loading = false; });
      }
    } finally {
      _newerIds.remove(revision);
    }
  }

  List<StudioTask> _merge(List<StudioTask> base, Set<String> ids, List<StudioTask> changes) {
    final updates = {for (final task in changes) if (ids.contains(task.id)) task.id: task};
    final tasks = <StudioTask>[];
    for (final old in base) {
      if (!ids.contains(old.id)) {
        tasks.add(old);
      } else if (updates.remove(old.id) case final updated?) {
        tasks.add(updated);
      }
    }
    if (updates.isEmpty) return tasks;
    final added = updates.values.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final merged = <StudioTask>[];
    var i = 0;
    for (final task in tasks) {
      while (i < added.length && !added[i].createdAt.isBefore(task.createdAt)) {
        merged.add(added[i++]);
      }
      merged.add(task);
    }
    return merged..addAll(added.skip(i));
  }

  Future<void> _act(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (!mounted) return;
      final message = error is StateError ? error.message : '操作失败，请重试';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  String _textFor(StudioTask task) => _searchText.putIfAbsent(task.id, () {
    final input = task.input;
    return '${input.prompt} ${input.provider.name} ${taskLabels[task.status]} '
        '${input.params.toJson().values.join(' ')} ${_categoryNames[task.categoryId] ?? ''}'.toLowerCase();
  });

  void _applyFilters({Set<String>? changed}) {
    // 无输出任务在排队、运行之间转换时，保留已排好的图片坐标。
    if (_outputs != null && (changed == null ||
        _outputs!.any((o) => changed.contains(o.task.id)) ||
        _tasks.any((t) => t.outputs.isNotEmpty && changed.contains(t.id)))) {
      _outputs = null;
      _masonry = null;
    }
    _visible = _tasks.where((t) =>
        (t.deletedAt != null) == _trash && (!_favorites || t.favorite) &&
        (_status == null || t.status == _status) &&
        (_category == null || (_category == '' ? t.categoryId == null : t.categoryId == _category)) &&
        (_search.isEmpty || _textFor(t).contains(_search))).toList();
  }

  void _filter(VoidCallback change) => setState(() {
    change();
    _applyFilters();
  });

  void _searchChanged(String value) {
    _searchTimer?.cancel();
    if (value.isEmpty || _tasks.length < 400) {
      _filter(() => _search = value.toLowerCase());
      return;
    }
    _searchTimer = Timer(const Duration(milliseconds: 160), () async {
      // 长历史首次搜索才构建索引，分段让出事件循环；后续只失效变更的任务。
      final slice = Stopwatch()..start();
      final tasks = _tasks;
      for (final task in tasks) {
        _textFor(task);
        if (slice.elapsedMilliseconds >= 4) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted || _searchController.text != value) return;
          if (tasks != _tasks) break;
          slice.reset();
        }
      }
      _filter(() => _search = value.toLowerCase());
    });
  }

  Future<void> _importImage() => _act(() async {
    final files = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'gif', 'svg'], webOptions: localFilePickerOptions());
    final providers = await widget.store.providers();
    final provider = providers.where((p) => p.enabled).firstOrNull ?? const ProviderConfig(id: 'local-import', name: '本地导入', baseUrl: 'https://local.invalid');
    for (final file in files) {
      final length = await file.length();
      if (length == null || length > 64 * 1024 * 1024) throw const FormatException('无法确认图片大小或图片超过 64 MB');
      final bytes = await file.readAsBytes();
      final asset = await widget.store.saveAsset(bytes, detectImageMime(bytes));
      await widget.store.importAsset(asset, provider);
    }
  });
  Future<void> _openPlugins() async {
    final assets = {for (final t in _tasks.where((t) => _selected.contains(t.id))) for (final a in t.outputs) a.id: a}.values.toList();
    if (assets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('所选任务没有图片')));
      return;
    }
    setState(_selected.clear);
    await Navigator.push<void>(context, MaterialPageRoute(builder: (_) => PluginToolsPage(store: widget.store, initialImages: assets)));
  }
  Future<void> _shareSelected() => _act(() async {
    final assets = {for (final t in _tasks.where((t) => _selected.contains(t.id))) for (final a in t.outputs) a.id: a}.values;
    if (assets.isEmpty) throw StateError('所选任务没有图片');
    final origin = shareOrigin(_batchMenuKey.currentContext);
    try {
      await shareImages(widget.store, assets, shareOrigin: origin);
    } on UnsupportedError {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(fileShareAlternative)));
    }
  });
  Future<void> _restoreLayout() async {
    final String? id;
    try {
      id = await widget.store.readGalleryLayout();
    } catch (_) {
      // 偏好损坏或不可读时仍可按默认历史浏览作品。
      return;
    }
    if (!mounted || _layoutChosen) return;
    final saved = _Layout.values.where((mode) => mode.id == id).firstOrNull;
    if (saved != null && saved != _layout) setState(() => _layout = saved);
  }

  void _selectLayout(_Layout mode) {
    // 恢复完成前点选已高亮的「历史」也算主动选择。
    _layoutChosen = true;
    if (_layout != mode) setState(() => _layout = mode);
    if (!_trash) unawaited(_act(() => widget.store.saveGalleryLayout(mode.id)));
  }

  Widget _mode(_Layout mode) {
    final selected = _layout == mode;
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: switch (mode) {
          _Layout.history => _pure ? '显示任务信息' : '任务历史',
          _Layout.masonry => mode.label,
          _Layout.grid => '纯图模式',
        },
        child: ChoiceChip(
          showCheckmark: false,
          label: Text(mode.label),
          labelStyle: Theme.of(context).textTheme.labelLarge!
              .copyWith(color: selected ? colors.onPrimary : colors.onSurface),
          selectedColor: colors.primary,
          selected: selected,
          onSelected: (_) => _selectLayout(mode),
        ),
      ),
    );
  }

  Widget _taskCenter() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: TextButton(onPressed: _reload, child: Text(_error!)),
      );
    }
    return TaskCenter(
      tasks: _tasks,
      labels: taskLabels,
      onRefresh: _reload,
      onDetail: (task) => _detail(task.id),
      onCancel: (task) => _act(() => widget.cancel(task.id)),
      onRetry: _retryTask,
      preview: (task) {
        if (task.outputs.isNotEmpty) return previewThumbnail(widget.store, task.outputs.first, fit: BoxFit.cover);
        if (isActiveTask(task)) return _TaskPreview(key: ValueKey(task.id), id: task.id);
        return const Icon(Icons.image_not_supported_outlined);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tasks = _visible;
    final images = _pure && !widget.tasksOpen ? _images : const <GeneratedOutput>[];
    return Scaffold(
      resizeToAvoidBottomInset: widget.composer == null,
      appBar: AppBar(
        title: Text(_trash ? '回收站' : widget.title ?? '作品'),
        leading: widget.tasksOpen
            ? IconButton(tooltip: '返回作品', onPressed: widget.onBackToWorks, icon: const Icon(Icons.arrow_back))
            : widget.title != null
            ? Icon(Icons.layers_outlined, color: Theme.of(context).colorScheme.primary)
            : null,
        titleSpacing: widget.title != null ? 0 : null,
        actions: [...widget.headerActions, const SizedBox(width: 6)],
      ),
      bottomNavigationBar: _trash ? null : widget.composer,
      body: SafeArea(
        top: false,
        bottom: widget.composer == null,
        child: Row(
          children: [
            if (widget.sidebar != null) ...[
              Padding(padding: const EdgeInsets.fromLTRB(12, 6, 0, 14), child: widget.sidebar!),
            ],
            Expanded(
              key: const ValueKey('gallery-results'),
              child: widget.tasksOpen
                  ? _taskCenter()
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        final filters = Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 6, 14, 4),
                              child: TextField(
                                controller: _searchController,
                                onChanged: _searchChanged,
                                decoration: InputDecoration(
                                  fillColor: Theme.of(context).colorScheme.surface,
                                  isDense: true,
                                  prefixIcon: const Icon(Icons.search),
                                  hintText: '搜索提示词、参数、供应商、分类…',
                                  suffixIconConstraints: const BoxConstraints(),
                                  suffixIcon: ValueListenableBuilder(
                                    valueListenable: _searchController,
                                    builder: (_, value, _) => value.text.isEmpty
                                        ? const SizedBox.shrink()
                                        : IconButton(
                                            tooltip: '清空搜索',
                                            onPressed: () {
                                              _searchController.clear();
                                              _searchChanged('');
                                            },
                                            icon: const Icon(Icons.close),
                                          ),
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(
                              height: 52,
                              child: ListView(
                                scrollDirection: Axis.horizontal,
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                children: [
                                  for (final mode in _Layout.values) _mode(mode),
                                  const VerticalDivider(indent: 16, endIndent: 16, width: 16),
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: FilterChip(
                                      label: const Text('收藏'),
                                      selected: _favorites,
                                      onSelected: (v) => _filter(() => _favorites = v),
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: ChoiceChip(
                                      label: const Text('全部分类'),
                                      selected: _category == null,
                                      onSelected: (_) => _filter(() => _category = null),
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: ChoiceChip(
                                      label: const Text('未分类'),
                                      selected: _category == '',
                                      onSelected: (_) => _filter(() => _category = ''),
                                    ),
                                  ),
                                  for (final c in _categories)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: ChoiceChip(
                                        label: Text(c['name'] as String),
                                        selected: _category == c['id'],
                                        onSelected: (_) => _filter(() => _category = c['id'] as String),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _selected.isEmpty
                                          ? (_pure ? '${images.length} 张图片' : '${tasks.length} 个任务')
                                          : '已选择 ${_selected.length} 项',
                                      style: Theme.of(context).textTheme.titleSmall,
                                    ),
                                  ),
                                  if (_selected.isNotEmpty) ...[
                                    IconButton(
                                      tooltip: '全选当前结果',
                                      onPressed: () => setState(
                                        () => _selected.addAll(
                                          _pure ? images.map((o) => o.task.id) : tasks.map((t) => t.id),
                                        ),
                                      ),
                                      icon: const Icon(Icons.select_all),
                                    ),
                                    PopupMenuButton<String>(
                                      key: _batchMenuKey,
                                      enabled: !_batchBusy,
                                      tooltip: '批量操作',
                                      onSelected: _batchAction,
                                      itemBuilder: (_) => [
                                        const PopupMenuItem(value: 'favorite', child: Text('批量收藏')),
                                        const PopupMenuItem(value: 'unfavorite', child: Text('取消收藏')),
                                        if (!kIsWeb)
                                          const PopupMenuItem(value: 'share', child: Text('批量导出图片')),
                                        if (!kIsWeb)
                                          const PopupMenuItem(value: 'plugins', child: Text('本地处理图片')),
                                        const PopupMenuItem(value: 'category', child: Text('设置分类')),
                                        PopupMenuItem(value: 'trash', child: Text(_trash ? '恢复' : '移入回收站')),
                                        if (_trash) const PopupMenuItem(value: 'purge', child: Text('永久删除')),
                                      ],
                                    ),
                                    IconButton(
                                      tooltip: '取消选择',
                                      onPressed: () => setState(_selected.clear),
                                      icon: const Icon(Icons.close),
                                    ),
                                  ] else ...[
                                    Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: PopupMenuButton<String>(
                                        tooltip: '筛选状态',
                                        onSelected: (v) => _filter(
                                          () => _status = v == 'all' ? null : TaskStatus.values.byName(v),
                                        ),
                                        itemBuilder: (_) => [
                                          const PopupMenuItem(value: 'all', child: Text('全部状态')),
                                          for (final entry in taskLabels.entries)
                                            PopupMenuItem(value: entry.key.name, child: Text(entry.value)),
                                        ],
                                        child: SizedBox(
                                          height: 44,
                                          child: Row(
                                            children: [
                                              Icon(
                                                Icons.tune,
                                                size: 18,
                                                color: Theme.of(context).colorScheme.primary,
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                _status == null ? '全部状态' : taskLabels[_status]!,
                                                style: Theme.of(context).textTheme.labelLarge,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (!_trash) ...[
                                      IconButton(
                                        tooltip: '导入图片',
                                        onPressed: _importImage,
                                        icon: const Icon(Icons.add_photo_alternate_outlined),
                                      ),
                                      IconButton(
                                        tooltip: '回收站',
                                        icon: const Icon(Icons.delete_outline),
                                        onPressed: () => Navigator.push(
                                          context,
                                          MaterialPageRoute<void>(
                                            builder: (_) => GalleryPage(
                                              store: widget.store,
                                              reuse: widget.reuse,
                                              retry: widget.retry,
                                              resumeRemote: widget.resumeRemote,
                                              cancel: widget.cancel,
                                              trash: true,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ],
                              ),
                            ),
                            if (_error != null)
                              ListTile(
                                title: Text(_error!),
                                trailing: TextButton(onPressed: _reload, child: const Text('重试')),
                              ),
                          ],
                        );
                        return Column(
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: constraints.maxHeight * .6),
                              child: SingleChildScrollView(primary: false, child: filters),
                            ),
                            Expanded(child: _results(tasks, images, constraints.maxWidth)),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  int _historyColumns(double width) => (width / 330).floor().clamp(1, 5);

  int _gridColumns(double viewportWidth) =>
      max(1, ((viewportWidth - _gridPadding.horizontal) / (220 + _gridGap)).ceil());

  Widget _results(List<StudioTask> tasks, List<GeneratedOutput> images, double width) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (tasks.isEmpty) {
      final message = _trash
          ? '回收站为空，删除的作品会保留 15 天'
          : _search.isNotEmpty || _favorites || _status != null || _category != null
          ? '没有符合条件的任务'
          : '还没有作品，写下提示词开始生成';
      return Center(child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(_trash ? Icons.delete_outline : Icons.image_outlined, size: 42, color: Theme.of(context).colorScheme.outline),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
        ]),
      ));
    }
    final colors = Theme.of(context).colorScheme;
    final Widget results;
    if (!_pure) {
      final columns = _historyColumns(width);
      final anchor = _historyAnchorTask == null ? -1 : tasks.indexWhere((task) => task.id == _historyAnchorTask);
      final firstRow = anchor < 0 ? 0 : anchor ~/ columns;
      final rows = (tasks.length + columns - 1) ~/ columns;
      Widget row(int row) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var col = 0; col < columns; col++)
            Expanded(
              child: row * columns + col < tasks.length
                  ? _card(tasks[row * columns + col])
                  : const SizedBox.shrink(),
            ),
        ],
      );
      results = CustomScrollView(
        key: const PageStorageKey(_Layout.history),
        controller: _scroll,
        center: _historyCenter,
        anchor: firstRow == 0 ? 0 : _historyViewportAnchor,
        slivers: [
          if (firstRow > 0)
            SliverPadding(
              padding: const EdgeInsets.only(left: 12, top: 4),
              sliver: SliverList.builder(
                itemCount: firstRow,
                itemBuilder: (_, i) => row(firstRow - 1 - i),
              ),
            ),
          SliverPadding(
            key: _historyCenter,
            padding: EdgeInsets.fromLTRB(12, firstRow == 0 ? 4 : 0, 0, 12),
            sliver: SliverList.builder(
              itemCount: rows - firstRow,
              itemBuilder: (_, i) => row(firstRow + i),
            ),
          ),
        ],
      );
    } else if (images.isEmpty) {
      results = ListView(
        controller: _scroll,
        children: const [
          Padding(
            padding: EdgeInsets.all(32),
            child: Text('任务尚无图片，请切换任务模式查看进度'),
          ),
        ],
      );
    } else {
      final available = width - _scrollGutter;
      final columns = _gridColumns(available);
      final contentWidth = available - _gridPadding.horizontal;
      if (_layout == _Layout.masonry && _masonry?.width != contentWidth) {
        _masonry = MasonryLayout(images, contentWidth, columns, _gridGap);
      }
      results = GridView.builder(
        key: PageStorageKey(_layout),
        controller: _scroll,
        padding: _gridPadding,
        gridDelegate: _layout == _Layout.masonry ? _masonry! : SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: _gridGap,
          mainAxisSpacing: _gridGap,
        ),
        itemCount: images.length,
        itemBuilder: (_, i) => _card(images[i].task, gridOutput: images[i]),
      );
    }
    return ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: RawScrollbar(
        controller: _scroll,
        thumbVisibility: true,
        interactive: true,
        scrollbarOrientation: ScrollbarOrientation.right,
        thickness: 5,
        radius: const Radius.circular(4),
        minThumbLength: 48,
        crossAxisMargin: 4,
        mainAxisMargin: 4,
        thumbColor: colors.onSurfaceVariant.withValues(alpha: .44),
        child: Padding(
          // 将拖动热区放在列表外，避免列表和卡片抢走手指手势。
          padding: const EdgeInsets.only(right: _scrollGutter),
          child: SizedBox.expand(
            key: _resultsViewport,
            child: RefreshIndicator(onRefresh: _reload, child: results),
          ),
        ),
      ),
    );
  }
  void _toggleTaskSelection(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Future<void> _openOutput(GeneratedOutput output) async {
    await openOutputPreview(
      context,
      widget.store,
      outputs: _images,
      initial: output,
      heroScope: _heroScope,
      prepareReturn: _prepareReturn,
      showActions: (anchor, output, close) => _imageActions(anchor, output, close),
    );
    if (mounted) setState(() => _returnPosition = null);
  }

  Future<void> _prepareReturn(GeneratedOutput output) async {
    final tasks = _visible;
    final position = output.position;
    final task = tasks.where((task) => task.id == position.taskId).firstOrNull;
    if (task == null ||
        position.index >= task.outputs.length ||
        task.outputs[position.index].id != position.assetId) {
      return;
    }
    setState(() {
      _returnPosition = position;
      if (!_pure) {
        if (position.index == 0) {
          _historyThumbnails.remove(position.taskId);
        } else {
          _historyThumbnails[position.taskId] = position;
        }
      }
    });
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_scroll.hasClients) return;

    final viewport = _resultsViewport.currentContext?.findRenderObject() as RenderBox?;
    if (viewport == null || viewport.size.isEmpty) return;
    final scroll = _scroll.position;
    if (_returnThumbnail.currentContext == null) {
      if (_pure) {
        final images = _images;
        final index = images.indexWhere((item) => item.position == position);
        final columns = _gridColumns(viewport.size.width);
        final stride = (viewport.size.width - _gridPadding.horizontal + _gridGap) / columns;
        if (index < 0) return;
        final offset = _gridPadding.top + (_layout == _Layout.masonry
            ? _masonry!.getGeometryForChildIndex(index).scrollOffset
            : (index ~/ columns) * stride);
        scroll.jumpTo((offset - scroll.viewportDimension * .25)
            .clamp(scroll.minScrollExtent, scroll.maxScrollExtent));
      } else {
        // 历史卡片高度不固定。以目标行重建懒加载列表的零点，
        // 不估算前面卡片的高度，也不逐屏经过中间任务。
        setState(() {
          _historyAnchorTask = position.taskId;
          _historyViewportAnchor = 0;
        });
        scroll.jumpTo(0);
      }
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      if (_historyCenter.currentContext?.findRenderObject() case final RenderSliver center when !_pure) {
        // 目标行靠近末尾时，让上方的任务填满剩余空间，避免落地后下面留出空屏。
        final extentAfter = center.geometry!.scrollExtent;
        final anchor = max(0.0, 1 - extentAfter / scroll.viewportDimension);
        if (anchor > 0) {
          setState(() => _historyViewportAnchor = anchor);
          await WidgetsBinding.instance.endOfFrame;
        }
      }
    }

    if (mounted) await revealPreviewThumbnail(_returnThumbnail, _resultsViewport);
  }

  Future<void> _imageActions(
    BuildContext anchor,
    GeneratedOutput output, [
    Future<void> Function()? close,
  ]) {
    final task = output.task;
    Future<void> afterPreview(FutureOr<void> Function() action) async {
      if (close != null) await close();
      if (mounted) await action();
    }

    final selected = _selected.contains(task.id);
    return showGeneratedImageActions(anchor, widget.store, output, more: [
      if (!_trash) (
        icon: Icons.add_photo_alternate_outlined,
        label: '作为参考图',
        run: () => afterPreview(() => widget.reuse(reuseOutput(output))),
      ),
      if (!_trash) (
        icon: Icons.draw_outlined,
        label: '编辑这张',
        run: () => afterPreview(() => _editGalleryOutput(output)),
      ),
      if (!kIsWeb) (
        icon: Icons.tune,
        label: '本地处理',
        run: () => afterPreview(() => Navigator.push<void>(
          context,
          MaterialPageRoute(builder: (_) => PluginToolsPage(
            store: widget.store, initialImages: [output.asset],
          )),
        )),
      ),
      if (_pure) (
        icon: task.favorite ? Icons.favorite : Icons.favorite_border,
        label: task.favorite ? '取消收藏' : '收藏',
        run: () => widget.store.updateTask(task.id, {'favorite': task.favorite ? 0 : 1}),
      ),
      (
        icon: Icons.info_outline,
        label: '查看任务详情',
        run: () => afterPreview(() => _detail(task.id, assetId: output.asset.id, outputIndex: output.index)),
      ),
      (
        icon: selected ? Icons.check_circle_outline : Icons.radio_button_unchecked,
        label: selected ? '取消选择任务' : '选择任务',
        run: () => afterPreview(() => _toggleTaskSelection(task.id)),
      ),
    ]);
  }

  Widget _thumbnail(GeneratedOutput output) => Builder(
    builder: (anchor) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _selected.isNotEmpty
          ? _toggleTaskSelection(output.task.id)
          : _openOutput(output),
      onLongPress: () => _pure || _selected.isNotEmpty
          ? _toggleTaskSelection(output.task.id)
          : _imageActions(anchor, output),
      onSecondaryTap: () => _imageActions(anchor, output),
      child: outputHero(
        key: _returnPosition == output.position ? _returnThumbnail : null,
        scope: _heroScope,
        output: output,
        store: widget.store,
        child: previewThumbnail(widget.store, output.asset, fit: _pure ? BoxFit.cover : BoxFit.contain),
      ),
    ),
  );

  GeneratedOutput? _historyOutput(StudioTask task) {
    if (task.outputs.isEmpty) return null;
    final saved = _historyThumbnails[task.id];
    final index = saved != null && saved.index < task.outputs.length &&
        task.outputs[saved.index].id == saved.assetId ? saved.index : 0;
    return (task: task, asset: task.outputs[index], index: index);
  }

  Widget _overlayIcon(IconData icon) => DecoratedBox(
    decoration: const ShapeDecoration(shape: CircleBorder(), color: Colors.black45),
    child: Padding(
      padding: const EdgeInsets.all(5),
      child: Icon(icon, color: Colors.white, size: 18),
    ),
  );

  Widget _card(StudioTask task, {GeneratedOutput? gridOutput}) {
    final selected = _selected.contains(task.id);
    final active = isActiveTask(task);
    void toggle() => _toggleTaskSelection(task.id);
    final output = gridOutput ?? _historyOutput(task);
    final image = output != null
        ? _thumbnail(output)
        : active
        ? _TaskPreview(key: ValueKey(task.id), id: task.id)
        : Icon(Icons.image_outlined, color: Theme.of(context).colorScheme.outline);
    if (gridOutput != null) {
      return Card(
        key: ValueKey('task-${task.id}-${gridOutput.index}'),
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: selected
              ? BorderSide(color: Theme.of(context).colorScheme.primary, width: 3)
              : BorderSide.none,
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            image,
            if (_selected.isNotEmpty)
              Positioned(
                top: 0,
                left: 0,
                child: IconButton(
                  tooltip: selected ? '取消选择任务' : '选择任务',
                  onPressed: toggle,
                  icon: Icon(
                    selected ? Icons.check_circle : Icons.radio_button_unchecked,
                    color: Colors.white,
                    shadows: const [Shadow(blurRadius: 5)],
                  ),
                ),
              )
            else ...[
              if (task.favorite)
                const Positioned(
                  top: 10,
                  left: 10,
                  child: IgnorePointer(
                    child: Icon(
                      Icons.favorite,
                      size: 20,
                      color: Colors.white,
                      shadows: [Shadow(blurRadius: 6)],
                    ),
                  ),
                ),
              Positioned(
                bottom: 0,
                right: 0,
                child: Builder(
                  builder: (anchor) => IconButton(
                    tooltip: '图片操作',
                    onPressed: () => _imageActions(anchor, gridOutput),
                    icon: _overlayIcon(Icons.more_horiz),
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    }
    final favorite = IconButton(
      tooltip: task.favorite ? '取消收藏' : '收藏',
      onPressed: () => _act(() => widget.store.updateTask(task.id, {'favorite': task.favorite ? 0 : 1})),
      icon: _overlayIcon(task.favorite ? Icons.favorite : Icons.favorite_border),
    );
    return Card(
      key: ValueKey('task-${task.id}-card'),
      clipBehavior: Clip.antiAlias,
      color: selected ? Theme.of(context).colorScheme.secondaryContainer : null,
      child: InkWell(
        onLongPress: toggle,
        onTap: () {
          if (_selected.isNotEmpty) {
            toggle();
          } else {
            _detail(task.id);
          }
        },
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 100,
                    height: 112,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: Container(
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: image,
                          ),
                        ),
                        Positioned(top: 0, left: 0, child: favorite),
                        Positioned(
                          top: 0,
                          right: 0,
                          child: IconButton(
                            tooltip: selected ? '取消选择任务' : '选择任务',
                            onPressed: toggle,
                            icon: _overlayIcon(selected ? Icons.check_circle : Icons.radio_button_unchecked),
                          ),
                        ),
                        if (task.outputs.length > 1)
                          Positioned(
                            bottom: 4,
                            right: 4,
                            child: IgnorePointer(
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  output!.index == 0
                                      ? '${task.outputs.length} 张'
                                      : '${output.index + 1}/${task.outputs.length}',
                                  style: const TextStyle(color: Colors.white, fontSize: 11),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          task.input.prompt.isEmpty ? '图片编辑' : task.input.prompt,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '${taskLabels[task.status]} · ${task.input.provider.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${task.input.params.size} · ${task.input.params.quality} · ${task.input.params.format.toUpperCase()}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${task.createdAt.toLocal()}'.split('.').first,
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (task.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: ErrorDetails(message: task.error!),
              ),
            if (active) const LinearProgressIndicator(minHeight: 2),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 4, 4),
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 2,
                children: [
                  if (!_trash)
                    IconButton(
                      tooltip: '复用配置',
                      onPressed: () => widget.reuse(task.input),
                      icon: const Icon(Icons.reply, size: 20),
                    ),
                  if (!_trash && output != null)
                    IconButton(
                      tooltip: '编辑输出',
                      onPressed: () => _editGalleryOutput(output),
                      icon: const Icon(Icons.edit_outlined, size: 20),
                    ),
                  if (!_trash && active)
                    IconButton(
                      tooltip: '停止生成',
                      onPressed: () => _act(() => widget.cancel(task.id)),
                      icon: const Icon(Icons.stop_circle_outlined, size: 20),
                    ),
                  if (!_trash && !active)
                    IconButton(
                      tooltip: '重试生成',
                      onPressed: () => _retryTask(task),
                      icon: const Icon(Icons.refresh, size: 20),
                    ),
                  if (!active)
                    IconButton(
                      tooltip: _trash ? '恢复记录' : '移入回收站',
                      onPressed: () => _taskAction(task, 'trash'),
                      icon: Icon(_trash ? Icons.restore : Icons.delete_outline, size: 20),
                    ),
                  if (_trash && !active)
                    IconButton(
                      tooltip: '永久删除',
                      onPressed: () => _purge([task.id]),
                      icon: const Icon(Icons.close, size: 20),
                    ),
                  PopupMenuButton<String>(
                    tooltip: '任务操作',
                    onSelected: (value) => _taskAction(task, value),
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: 'detail', child: Text('查看详情')),
                      if (!_trash) const PopupMenuItem(value: 'category', child: Text('设置分类')),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _retryTask(StudioTask task) async {
    final confirm = await showDialog<bool>(context: context, builder: (context) => AlertDialog(title: const Text('重新生成？'), content: const Text('重新请求供应商可能再次计费，已有图片会保留。如需继续查询远端结果或重新下载，请先查看详情。'), actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新生成'))]));
    if (confirm == true) await _act(() => widget.retry(task.id));
  }
  Future<void> _editGalleryOutput(GeneratedOutput output) async {
    final result = await Navigator.push<ImageEditResult>(context, MaterialPageRoute(builder: (_) => ImageEditorPage(store: widget.store, source: output.asset)));
    if (result != null && mounted) widget.reuse(reuseOutput(output, edit: result));
  }
  Future<void> _taskAction(StudioTask task, String action) async {
    if (action == 'detail') { await _detail(task.id); return; }
    if (action == 'category') { setState(() { _selected.clear(); _selected.add(task.id); }); await _moveCategory(); return; }
    if (action == 'purge') { await _purge([task.id]); return; }
    await _act(() => _trash
        ? widget.store.updateTask(task.id, {'deleted_at': null})
        : _moveToTrash(context, widget.store, {task.id}));
  }
  Future<void> _batchAction(String action) async {
    if (action == 'share') { await _shareSelected(); return; }
    if (action == 'plugins') { await _openPlugins(); return; }
    if (action == 'category') { await _moveCategory(); return; }
    if (action == 'trash') { await _batchTrash(!_trash); return; }
    if (action == 'purge') { await _purge(_selected.toList()); return; }
    await _batchUpdate({'favorite': action == 'favorite' ? 1 : 0}, clear: false);
  }
  Future<void> _purge(List<String> ids) async {
    final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(title: const Text('永久删除？'), content: Text('将永久删除 ${ids.length} 个任务及不再引用的图片，此操作不可撤销。'), actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('永久删除'))]));
    if (confirmed != true || !mounted) return;
    final selected = ids.toSet();
    await _batchWrite(selected, () => widget.store.purgeTasks(selected));
  }

  Future<void> _batchTrash(bool trash) {
    if (!trash) return _batchUpdate({'deleted_at': null});
    final ids = Set.of(_selected);
    return _batchWrite(ids, () => _moveToTrash(context, widget.store, ids));
  }

  Future<void> _batchUpdate(Map<String, Object?> changes, {bool clear = true}) {
    final ids = Set.of(_selected);
    return _batchWrite(ids, () => widget.store.updateTasks(ids, changes), clear: clear);
  }

  Future<void> _batchWrite(Set<String> ids, Future<void> Function() write, {bool clear = true}) async {
    if (_batchBusy || ids.isEmpty) return;
    setState(() => _batchBusy = true);
    try {
      await _act(() async {
        await write();
        if (mounted && clear) setState(() => _selected.removeAll(ids));
      });
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _moveCategory() async {
    final category = await showModalBottomSheet<String>(context: context, showDragHandle: true, builder: (context) => SafeArea(child: ListView(shrinkWrap: true, children: [ListTile(title: const Text('不分类'), onTap: () => Navigator.pop(context, '')), for (final c in _categories) ListTile(title: Text(c['name'] as String), onTap: () => Navigator.pop(context, c['id'] as String))])));
    if (category == null || !mounted) return;
    await _batchUpdate({'category_id': category.isEmpty ? null : category});
  }
  Future<void> _detail(String id, {String? assetId, int? outputIndex}) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => TaskDetailPage(store: widget.store, taskId: id, reuse: widget.reuse, retry: widget.retry, resumeRemote: widget.resumeRemote, cancel: widget.cancel, initialAssetId: assetId, initialOutputIndex: outputIndex, browseTasks: () => widget.tasksOpen ? _tasks.where((t) => t.deletedAt == null).toList() : _visible)));
  }
}
class TaskDetailPage extends StatefulWidget {
  const TaskDetailPage({super.key, required this.store, required this.taskId, required this.reuse, required this.retry, required this.cancel, this.resumeRemote, this.initialAssetId, this.initialOutputIndex, this.browseTasks});
  final StudioStore store;
  final String taskId;
  final String? initialAssetId;
  final int? initialOutputIndex;
  final ValueChanged<GenerationInput> reuse;
  final Future<void> Function(String) retry, cancel;
  final Future<void> Function(String)? resumeRemote;
  final List<StudioTask> Function()? browseTasks;
  @override
  State<TaskDetailPage> createState() => _TaskDetailPageState();
}
class _TaskDetailPageState extends State<TaskDetailPage> {
  final _outputKey = GlobalKey();
  final _previewBox = GlobalKey();
  final _detailViewport = GlobalKey();
  final _heroScope = Object();
  late String _taskId = widget.taskId;
  StudioTask? _task;
  bool _canResume = false;
  String? _error;
  int _loadRevision = 0;
  bool _saving = false;
  int _index = 0;
  bool _positioned = false;
  PageController? _pagerController;
  PageController get _pager => _pagerController ??= PageController(initialPage: _index + (_task!.outputs.length > 1 ? 1 : 0));
  @override
  void initState() { super.initState(); widget.store.addListener(_storeChanged); unawaited(_load()); }
  @override
  void dispose() { widget.store.removeListener(_storeChanged); _pagerController?.dispose(); super.dispose(); }
  void _storeChanged() {
    final ids = widget.store.changedTaskIds;
    if (ids == null || ids.contains(_taskId)) unawaited(_load());
  }

  Future<void> _load({OutputPosition? landing}) async {
    final revision = ++_loadRevision;
    try {
      final task = await widget.store.task(_taskId);
      final canResume = widget.resumeRemote != null && task != null && task.deletedAt == null &&
          ([TaskStatus.error, TaskStatus.partialError, TaskStatus.interrupted].contains(task.status)) &&
          (await widget.store.remoteCheckpoints(task.id, task.attempt)).isNotEmpty;
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        if (landing != null && task != null) {
          _index = _landingIndex(task, landing);
        } else if (!_positioned && task != null) {
          _positioned = true;
          final at = widget.initialOutputIndex ?? task.outputs.indexWhere((a) => a.id == widget.initialAssetId);
          _index = at < 0 ? 0 : at;
        }
        if (task != null && _index >= task.outputs.length) _index = task.outputs.isEmpty ? 0 : task.outputs.length - 1;
        _task = task;
        _canResume = canResume;
        _error = task == null ? '该任务已被永久删除' : null;
      });
      final page = _index + ((task?.outputs.length ?? 0) > 1 ? 1 : 0);
      if (_pagerController?.hasClients == true && _pager.page?.round() != page) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && revision == _loadRevision && _pagerController?.hasClients == true) _pager.jumpToPage(page);
        });
      }
    } catch (_) {
      if (mounted && revision == _loadRevision) setState(() => _error = '无法读取任务');
    }
  }
  int _landingIndex(StudioTask task, OutputPosition landing) =>
      landing.index < task.outputs.length && task.outputs[landing.index].id == landing.assetId
          ? landing.index
          : 0;

  Future<void> _prepareReturn(GeneratedOutput output) async {
    final landing = output.position;
    if (_taskId != landing.taskId) {
      _taskId = landing.taskId;
      await _load(landing: landing);
    } else if (_task case final task?) {
      setState(() => _index = _landingIndex(task, landing));
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _pagerController?.hasClients != true) return;
    final page = _index + (_task!.outputs.length > 1 ? 1 : 0);
    if (_pager.page?.round() != page) {
      _pager.jumpToPage(page);
      await WidgetsBinding.instance.endOfFrame;
    }
    if (mounted) await revealPreviewThumbnail(_previewBox, _detailViewport);
  }

  Future<void> _openOutput(GeneratedOutput output) {
    final filtered = widget.browseTasks?.call();
    final tasks = filtered != null && filtered.any((task) => task.id == output.task.id)
        ? filtered.map((task) => task.id == output.task.id ? output.task : task)
        : [output.task];
    return openOutputPreview(
      context,
      widget.store,
      outputs: generatedOutputs(tasks),
      initial: output,
      heroScope: _heroScope,
      prepareReturn: _prepareReturn,
      showActions: (anchor, output, close) => _imageActions(anchor, output, close),
    );
  }

  Future<void> _imageActions(
    BuildContext anchor,
    GeneratedOutput output, [
    Future<void> Function()? close,
  ]) {
    Future<void> afterPreview(FutureOr<void> Function() action) async {
      if (close != null) await close();
      if (mounted) await action();
    }

    return showGeneratedImageActions(anchor, widget.store, output, more: [
      (
        icon: Icons.add_photo_alternate_outlined,
        label: '作为参考图',
        run: () => afterPreview(() => _reuseOutput(output)),
      ),
      (
        icon: Icons.draw_outlined,
        label: '编辑这张',
        run: () => afterPreview(() => _editOutput(output)),
      ),
      if (!kIsWeb) (
        icon: Icons.tune,
        label: '本地处理',
        run: () => afterPreview(() => _openPluginToolsFor(output.asset)),
      ),
    ]);
  }
  Future<void> _saveImage(ImageAsset asset) async {
    if (_saving) return;
    setState(() { _saving = true; _error = null; });
    try {
      final saved = await saveImageToDevice(widget.store, asset,
        removeC2pa: (await widget.store.removeC2paOnSave).value,
      );
      if (saved && mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(kIsWeb ? '已发起浏览器下载' : '图片已保存')));
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message ?? '保存失败，请检查存储空间');
    } catch (_) {
      if (mounted) setState(() => _error = '无法保存图片，请确认本地图片存在且存储空间充足');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
  Future<void> _action(Future<void> Function() action) async {
    try { await action(); } catch (_) { if (mounted) setState(() => _error = '操作失败，请检查供应商或存储空间'); }
  }
  @override
  Widget build(BuildContext context) {
    final task = _task;
    if (task == null) return Scaffold(appBar: AppBar(title: const Text('作品详情')), body: Center(child: Text(_error ?? '正在读取…')));
    final active = isActiveTask(task);
    final info = <Widget>[
      if (active) const LinearProgressIndicator(),
      if (active && task.outputs.isEmpty) _TaskPreview(key: ValueKey(task.id), id: task.id, detail: true),
      SelectableText(task.input.prompt, style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      Text('${task.input.provider.name} · ${task.input.params.size} · ${task.input.params.quality} · ${task.input.params.format}'),
      Text('${task.createdAt.toLocal()} · 第 ${task.attempt} 次执行'),
      if (task.error != null) Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: ErrorDetails(message: task.error!)),
      if (_error != null) Text(_error!),
      const SizedBox(height: 20),
      Wrap(spacing: 12, runSpacing: 12, children: [
        if (active) OutlinedButton.icon(onPressed: () => _action(() => widget.cancel(task.id)), icon: const Icon(Icons.stop), label: const Text('取消任务')),
        if (_canResume) OutlinedButton.icon(onPressed: () => _action(() => widget.resumeRemote!(task.id)), icon: const Icon(Icons.sync), label: const Text('继续查询远端结果')),
        if (!active && task.deletedAt == null) OutlinedButton.icon(onPressed: () async {
          final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(title: const Text('重新生成？'), content: const Text('将使用原始参数再次请求，可能产生新的费用。已有图片会保留。若只是下载失败，请使用重新下载。'), actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新生成'))]));
          if (confirmed == true) await _action(() => widget.retry(task.id));
        }, icon: const Icon(Icons.refresh), label: const Text('原位重试')),
        if (!active) OutlinedButton.icon(onPressed: () => _action(() async { final count = await retrySavedDownloads(widget.store, task.id); if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(count == 0 ? '没有待下载的结果' : '已恢复 $count 张图片'))); }), icon: const Icon(Icons.cloud_download_outlined), label: const Text('重新下载已有结果')),
        OutlinedButton.icon(onPressed: () { widget.reuse(task.input); Navigator.pop(context); }, icon: const Icon(Icons.tune), label: const Text('复用参数')),
        if (!active) OutlinedButton.icon(onPressed: () => _action(() => task.deletedAt == null ? _moveToTrash(context, widget.store, {task.id}) : widget.store.updateTask(task.id, {'deleted_at': null})), icon: Icon(task.deletedAt == null ? Icons.delete_outline : Icons.restore), label: Text(task.deletedAt == null ? '移入回收站' : '恢复')),
        if (task.deletedAt != null && !active) TextButton(onPressed: () async { final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(title: const Text('彻底删除此任务？'), content: const Text('此操作不可撤销。'), actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')), FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('彻底删除'))])); if (confirmed == true) await _action(() async { await widget.store.purgeTask(task.id); if (context.mounted) Navigator.pop(context); }); }, child: const Text('彻底删除')),
      ]),
    ];
    final more = <Widget>[
      if (task.input.parentTaskId != null) ListTile(leading: const Icon(Icons.account_tree_outlined), title: const Text('查看来源任务'), onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => TaskDetailPage(store: widget.store, taskId: task.input.parentTaskId!, reuse: widget.reuse, retry: widget.retry, resumeRemote: widget.resumeRemote, cancel: widget.cancel, browseTasks: widget.browseTasks)))),
      ExpansionTile(title: const Text('参数快照'), children: [SelectableText(const JsonEncoder.withIndent('  ').convert(task.input.toJson()))]),
    ];
    return Scaffold(
      appBar: AppBar(title: Text(taskLabels[task.status]!), actions: [IconButton(tooltip: '复制提示词', onPressed: () => Clipboard.setData(ClipboardData(text: task.input.prompt)), icon: const Icon(Icons.copy))]),
      body: SafeArea(top: false, child: LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= 860 && task.outputs.isNotEmpty;
        final output = task.outputs.isEmpty ? null : KeyedSubtree(
          key: _outputKey,
          child: _outputSection(task, previewHeight: wide ? (constraints.maxHeight - 144).clamp(180.0, 760.0) : 360),
        );
        return ListView(key: _detailViewport, padding: const EdgeInsets.all(16), children: [
          if (wide)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: output!),
              const SizedBox(width: 24),
              SizedBox(width: (constraints.maxWidth * .33).clamp(300.0, 420.0), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [...info, ...more])),
            ])
          else ...[...info, ?output, ...more],
        ]);
      })),
    );
  }
  Widget _outputSection(StudioTask task, {required double previewHeight}) {
    final outputs = task.outputs;
    final index = _index < outputs.length ? _index : outputs.length - 1;
    final asset = outputs[index];
    final output = (task: task, asset: asset, index: index);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 16),
      SizedBox(
        key: _previewBox,
        height: previewHeight,
        child: loopingImagePages(
          controller: _pager,
          count: outputs.length,
          onChanged: (value) => setState(() => _index = value),
          itemBuilder: (anchor, i, page) {
            final item = (task: task, asset: outputs[i], index: i);
            final image = previewThumbnail(widget.store, item.asset);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _openOutput(item),
              onLongPress: () => _imageActions(anchor, item),
              onSecondaryTap: () => _imageActions(anchor, item),
              child: page == (outputs.length > 1 ? i + 1 : 0)
                  ? outputHero(scope: _heroScope, output: item, store: widget.store, child: image)
                  : image,
            );
          },
        ),
      ),
      if (outputs.length > 1) Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        IconButton(tooltip: '上一张', onPressed: () => _pager.previousPage(duration: const Duration(milliseconds: 200), curve: Curves.easeOut), icon: const Icon(Icons.chevron_left)),
        Text('${index + 1}/${outputs.length}'),
        IconButton(tooltip: '下一张', onPressed: () => _pager.nextPage(duration: const Duration(milliseconds: 200), curve: Curves.easeOut), icon: const Icon(Icons.chevron_right)),
      ]),
      Wrap(alignment: WrapAlignment.center, crossAxisAlignment: WrapCrossAlignment.center, children: [
        TextButton.icon(onPressed: _saving ? null : () => _saveImage(asset), icon: const Icon(Icons.download_outlined), label: Text(_saving ? '正在保存…' : '保存到设备')),
        SizedBox(width: 240, child: RemoveC2paSwitch(widget.store)),
      ]),
      Wrap(children: [
        if (supportsFileShare) Builder(builder: (anchorContext) => TextButton.icon(
          onPressed: () => _action(() async {
            try {
              await shareImages(widget.store, [asset], shareOrigin: shareOrigin(anchorContext));
            } on UnsupportedError {
              if (mounted) setState(() => _error = fileShareAlternative);
            }
          }),
          icon: const Icon(Icons.ios_share), label: const Text('分享 / 导出'),
        )),
        TextButton.icon(onPressed: () => _reuseOutput(output), icon: const Icon(Icons.add_photo_alternate_outlined), label: const Text('作为参考图')),
        TextButton.icon(onPressed: () => _editOutput(output), icon: const Icon(Icons.draw_outlined), label: const Text('编辑这张')),
        if (!kIsWeb) TextButton.icon(onPressed: () => _openPluginToolsFor(asset), icon: const Icon(Icons.tune), label: const Text('本地处理')),
      ]),
    ]);
  }
  void _openPluginToolsFor(ImageAsset asset) => Navigator.push<void>(context, MaterialPageRoute(builder: (_) => PluginToolsPage(store: widget.store, initialImages: [asset])));
  void _reuseOutput(GeneratedOutput output, {ImageEditResult? edit}) {
    widget.reuse(reuseOutput(output, edit: edit));
    Navigator.pop(context);
  }
  Future<void> _editOutput(GeneratedOutput output) async {
    final result = await Navigator.push<ImageEditResult>(context, MaterialPageRoute(builder: (_) => ImageEditorPage(store: widget.store, source: output.asset)));
    if (result == null || !mounted) return;
    _reuseOutput(output, edit: result);
  }
}

class _TaskPreview extends StatefulWidget {
  const _TaskPreview({super.key, required this.id, this.detail = false});

  final String id;
  final bool detail;

  @override
  State<_TaskPreview> createState() => _TaskPreviewState();
}

class _TaskPreviewState extends State<_TaskPreview> {
  late final StreamSubscription<String> _changes;

  @override
  void initState() {
    super.initState();
    _changes = BackgroundTasks.previewChanges.listen((id) {
      if (id == widget.id) setState(() {});
    });
  }

  @override
  void dispose() {
    _changes.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bytes = BackgroundTasks.previews[widget.id];
    if (bytes == null) {
      return widget.detail
          ? const SizedBox.shrink()
          : Icon(Icons.hourglass_top, color: Theme.of(context).colorScheme.outline);
    }
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final image = Image(
      image: ResizeImage(
        MemoryImage(bytes),
        width: (ratio * (widget.detail ? 480 : 100)).ceil(),
        height: (ratio * (widget.detail ? 280 : 112)).ceil(),
        policy: ResizeImagePolicy.fit,
      ),
      fit: BoxFit.contain,
      gaplessPlayback: true,
      height: widget.detail ? 280 : null,
      errorBuilder: (_, _, _) => widget.detail
          ? const Text('正在生成预览…')
          : const Icon(Icons.image_outlined),
    );
    return widget.detail
        ? Column(children: [
            const SizedBox(height: 12),
            image,
            const Text('临时预览 · 最终图片生成后自动保存'),
          ])
        : image;
  }
}
