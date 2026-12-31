import 'package:flutter/material.dart';

import '../../models/models.dart';
import 'error_details.dart';

bool isActiveTask(StudioTask task) =>
    task.status == TaskStatus.running || task.status == TaskStatus.queued;

enum _Group {
  all('全部'),
  active('进行中'),
  issues('需处理'),
  finished('已结束');

  const _Group(this.label);
  final String label;

  static _Group of(StudioTask task) => switch (task.status) {
    TaskStatus.running || TaskStatus.queued => active,
    TaskStatus.interrupted ||
    TaskStatus.error ||
    TaskStatus.partialError => issues,
    TaskStatus.done || TaskStatus.aborted => finished,
  };
}

/// 使用图库已合并的快照，不跟随作品的搜索和分类条件。
class TaskCenter extends StatefulWidget {
  const TaskCenter({
    super.key,
    required this.tasks,
    required this.preview,
    required this.onDetail,
    required this.onCancel,
    required this.onRetry,
    required this.onRefresh,
    required this.labels,
  });

  final List<StudioTask> tasks;
  final Widget Function(StudioTask) preview;
  final ValueChanged<StudioTask> onDetail, onCancel, onRetry;
  final Future<void> Function() onRefresh;
  final Map<TaskStatus, String> labels;

  @override
  State<TaskCenter> createState() => _TaskCenterState();
}

class _TaskCenterState extends State<TaskCenter> {
  _Group _group = _Group.all;
  late Map<_Group, List<StudioTask>> _groups = _partition();

  Map<_Group, List<StudioTask>> _partition() {
    final groups = {for (final g in _Group.values) g: <StudioTask>[]};
    for (final task in widget.tasks) {
      if (task.deletedAt == null) groups[_Group.of(task)]!.add(task);
    }
    for (final group in [_Group.active, _Group.issues, _Group.finished]) {
      groups[_Group.all]!.addAll(groups[group]!);
    }
    return groups;
  }

  @override
  void didUpdateWidget(TaskCenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tasks != widget.tasks) _groups = _partition();
  }

  @override
  Widget build(BuildContext context) {
    final tasks = _groups[_group]!;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: RefreshIndicator(
          onRefresh: widget.onRefresh,
          child: ListView.builder(
            key: PageStorageKey(_group),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            itemCount: tasks.isEmpty ? 2 : tasks.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Wrap(
                    spacing: 6,
                    children: [
                      for (final g in _Group.values)
                        ChoiceChip(
                          label: Text('${g.label} ${_groups[g]!.length}'),
                          labelPadding: const EdgeInsets.symmetric(
                            horizontal: 5,
                          ),
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          labelStyle: Theme.of(context).textTheme.labelLarge,
                          selected: _group == g,
                          showCheckmark: false,
                          onSelected: (_) => setState(() => _group = g),
                        ),
                    ],
                  ),
                );
              }
              if (tasks.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 60),
                  child: Center(child: Text('暂无任务')),
                );
              }
              return _item(context, tasks[i - 1]);
            },
          ),
        ),
      ),
    );
  }

  Widget _item(BuildContext context, StudioTask task) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final group = _Group.of(task);
    final active = group == _Group.active;
    final issue = group == _Group.issues;
    final params = task.input.params;
    final count = active && task.outputs.isNotEmpty
        ? '已保存 ${task.outputs.length} 张'
        : '${params.count} 张';
    final color = issue
        ? colors.error
        : active
        ? colors.primary
        : colors.secondary;
    final prompt = task.input.prompt;
    return Card(
      key: ValueKey('queue-${task.id}'),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => widget.onDetail(task),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    issue
                        ? Icons.error_outline
                        : active
                        ? Icons.schedule
                        : Icons.history,
                    size: 18,
                    color: color,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    widget.labels[task.status]!,
                    style: theme.textTheme.titleSmall!.copyWith(color: color),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${task.createdAt.toLocal()}'.substring(0, 16),
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  SizedBox.square(
                    dimension: 82,
                    child: Material(
                      borderRadius: BorderRadius.circular(14),
                      clipBehavior: Clip.antiAlias,
                      color: colors.surfaceContainerLow,
                      child: widget.preview(task),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          prompt.isEmpty ? '图片编辑' : prompt,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${task.input.provider.name} · ${params.size == 'auto' ? '自动尺寸' : params.size} · $count',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (task.status == TaskStatus.running)
                const Padding(
                  padding: EdgeInsets.only(top: 14),
                  child: LinearProgressIndicator(minHeight: 3),
                ),
              if (task.error case final message?)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: ErrorDetails(message: message),
                ),
              if (active || issue || task.status == TaskStatus.aborted)
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => widget.onDetail(task),
                      child: const Text('查看详情'),
                    ),
                    if (active)
                      TextButton.icon(
                        onPressed: () => widget.onCancel(task),
                        icon: const Icon(Icons.stop_circle_outlined),
                        label: const Text('取消任务'),
                      )
                    else
                      TextButton.icon(
                        onPressed: () => widget.onRetry(task),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重试'),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
