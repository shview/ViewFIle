import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'design.dart';

Future<String?> chooseCsvDestination(String suggestedName) async {
  final location = await getSaveLocation(
    suggestedName: suggestedName,
    confirmButtonText: '保存 CSV',
    acceptedTypeGroups: const [
      XTypeGroup(label: 'CSV 文件', extensions: ['csv']),
    ],
  );
  return location?.path;
}

Future<int?> showCsvExportProgress(
  BuildContext context, {
  required String title,
  required Future<int> Function(
    void Function(int written, int total) onProgress,
    bool Function() isCancelled,
  )
  write,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final progress = ValueNotifier<(int, int)?>(null);
  var cancelled = false;
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 275),
        child: ValueListenableBuilder(
          valueListenable: progress,
          builder: (context, value, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(
                value: value == null
                    ? null
                    : value.$2 == 0
                    ? 1
                    : (value.$1 / value.$2).clamp(0.0, 1.0),
              ),
              const SizedBox(height: 12),
              Text(
                value == null
                    ? '正在准备数据…'
                    : '已写入 ${countLabel(value.$1)} / ${countLabel(value.$2)} 项',
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            cancelled = true;
            Navigator.pop(context);
          },
          child: const Text('取消导出'),
        ),
      ],
    ),
  );
  unawaited(navigator.push(route).then((_) => cancelled = true));
  try {
    return await write(
      (written, total) => progress.value = (written, total),
      () => cancelled || !navigator.mounted,
    );
  } on DesktopCsvExportCancelled {
    return null;
  } finally {
    if (navigator.mounted && route.isActive) navigator.removeRoute(route);
    await route.completed;
    progress.dispose();
  }
}
