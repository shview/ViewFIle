import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';

class _Store extends DesktopSnapshotStore {
  _Store() : super(directory: '.');
  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];
  @override
  Future<String?> loadAppearance() async => 'light';
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

void main() {
  testWidgets('closing the window asks while a transfer or export runs', (
    tester,
  ) async {
    await tester.pumpWidget(ViewFileApp(adb: _Adb(), store: _Store()));
    await tester.pump();

    final gate = Completer<void>();
    final work = DesktopActivity.instance.run(() => gate.future);
    expect(DesktopActivity.instance.isActive, isTrue);
    final exit = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('仍有操作进行中'), findsOneWidget);

    await tester.tap(find.text('继续等待'));
    await tester.pump();
    expect(await exit, AppExitResponse.cancel);
    // Let the dismissed dialog finish leaving the screen.
    await tester.pumpAndSettle();

    // Once nothing is running the window closes without asking.
    gate.complete();
    await tester.pump();
    await work;
    expect(DesktopActivity.instance.isActive, isFalse);
    final again = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('仍有操作进行中'), findsNothing);
    expect(await again, AppExitResponse.exit);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('choosing to leave anyway lets the shutdown run', (tester) async {
    await tester.pumpWidget(ViewFileApp(adb: _Adb(), store: _Store()));
    await tester.pump();
    final gate = Completer<void>();
    final work = DesktopActivity.instance.run(() => gate.future);
    final exit = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('仍然退出'));
    await tester.pump();
    expect(await exit, AppExitResponse.exit);
    gate.complete();
    await tester.pump();
    await work;
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
