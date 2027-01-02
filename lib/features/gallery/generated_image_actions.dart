import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../notice.dart';
import '../../data/studio_store.dart';
import '../../models/models.dart';
import '../../platform/media.dart';
import '../editor/image_editor_page.dart';
import 'image_preview.dart';

typedef ImageAction = ({
  IconData icon,
  String label,
  Future<void> Function() run,
});

Rect? shareOrigin(BuildContext? context) {
  final box = context?.findRenderObject();
  return box is RenderBox && box.attached && box.hasSize
      ? box.localToGlobal(Offset.zero) & box.size
      : null;
}

// 偏好写入与图片导出可能以任意顺序完成，保存成功时保留仍在显示的警告。
class ImageSaveFeedback {
  Future<SnackBarClosedReason>? _warning;

  void preferenceFailed(ScaffoldMessengerState messenger) async {
    final warning = messenger.showNotice('未能记住保存偏好，本次仍生效', error: true);
    _warning = warning;
    await warning;
    if (_warning == warning) _warning = null;
  }

  void saved(ScaffoldMessengerState messenger) {
    if (_warning == null) {
      messenger.showNotice(kIsWeb ? '已发起浏览器下载' : '图片已保存');
    }
  }
}

class RemoveC2paSwitch extends StatelessWidget {
  const RemoveC2paSwitch(this.store, this.feedback, {super.key});

  final StudioStore store;
  final ImageSaveFeedback feedback;

  @override
  Widget build(BuildContext context) => FutureBuilder<ValueNotifier<bool>>(
    future: store.removeC2paOnSave,
    builder: (context, snapshot) {
      if (snapshot.hasError) return const Text('无法读取保存偏好');
      final preference = snapshot.data;
      if (preference == null) return const SizedBox(height: 48);
      return ValueListenableBuilder<bool>(
        valueListenable: preference,
        builder: (context, value, _) => SwitchListTile(
          dense: true,
          title: const Text('移除 C2PA 元数据'),
          value: value,
          onChanged: (next) async {
            final messenger = ScaffoldMessenger.of(context);
            try {
              await store.setRemoveC2paOnSave(next);
            } catch (_) {
              if (messenger.mounted) {
                feedback.preferenceFailed(messenger);
              }
            }
          },
        ),
      );
    },
  );
}

Future<void> showGeneratedImageActions(
  BuildContext context,
  StudioStore store,
  GeneratedOutput output, {
  List<ImageAction> more = const [],
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final feedback = ImageSaveFeedback();
  final ImageAction save = (
    icon: Icons.download_outlined,
    label: '保存到设备',
    run: () async {
      final saved = await saveImageToDevice(
        store,
        output.asset,
        removeC2pa: (await store.removeC2paOnSave).value,
      );
      if (saved && messenger.mounted) {
        feedback.saved(messenger);
      }
    },
  );
  final actions = <ImageAction>[
    (
      icon: Icons.ios_share,
      label: '分享图片',
      run: () async {
        await shareImages(store, [
          output.asset,
        ], shareOrigin: shareOrigin(context));
      },
    ),
    save,
    ...more,
  ];

  final action = await showModalBottomSheet<ImageAction>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * .8,
    ),
    builder: (sheetContext) {
      final prompt = output.task.input.prompt;
      return SafeArea(
        top: false,
        child: ListView(
          key: const ValueKey('generated-image-actions'),
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            ListTile(
              leading: SizedBox.square(
                dimension: 44,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: previewThumbnail(store, output.asset),
                ),
              ),
              title: Text(
                prompt.isEmpty ? '图片操作' : prompt,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '第 ${output.index + 1} 张 · 共 ${output.task.outputs.length} 张',
              ),
            ),
            const Divider(),
            for (final action in actions) ...[
              ListTile(
                leading: Icon(action.icon),
                title: Text(action.label),
                onTap: () => Navigator.pop(sheetContext, action),
              ),
              if (action == save) RemoveC2paSwitch(store, feedback),
            ],
          ],
        ),
      );
    },
  );
  if (action == null || !context.mounted) return;
  try {
    await action.run();
  } on UnsupportedError {
    if (messenger.mounted) {
      messenger.showNotice(fileShareAlternative, error: true);
    }
  } on PlatformException catch (error) {
    if (messenger.mounted) {
      messenger.showNotice(error.message ?? '操作失败，请重试', error: true);
    }
  } catch (_) {
    if (messenger.mounted) {
      messenger.showNotice('操作失败，请重试', error: true);
    }
  }
}

GenerationInput reuseOutput(GeneratedOutput output, {ImageEditResult? edit}) {
  final task = output.task;
  return GenerationInput(
    taskId: newId(),
    provider: task.input.provider,
    prompt: task.input.prompt,
    params: task.input.params,
    references: [output.asset],
    mask: edit?.mask,
    markup: edit?.markup,
    parentTaskId: task.id,
    parentAssetId: output.asset.id,
  );
}
