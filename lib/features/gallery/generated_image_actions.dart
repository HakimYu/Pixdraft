import 'package:flutter/material.dart';

import '../../models/models.dart';
import '../editor/image_editor_page.dart';
import 'image_preview.dart';

Rect? shareOrigin(BuildContext? context) {
  final box = context?.findRenderObject();
  return box is RenderBox && box.attached && box.hasSize
      ? box.localToGlobal(Offset.zero) & box.size
      : null;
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
