import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';
import 'package:viewfile_desktop/ui/kit.dart';

const _phoneA = DesktopDevice('a', 'Phone A', 'device', transportId: 10);
const _phoneB = DesktopDevice('b', 'Phone B', 'device', transportId: 20);
const _pendingB = DesktopDevice(
  'b',
  'Phone B',
  'unauthorized',
  transportId: 20,
);
const _repluggedA = DesktopDevice('a', 'Phone A', 'device', transportId: 11);

class _EnumerationAdb extends DesktopAdb {
  @override
  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) async =>
      'List of devices attached\n'
      '   abc   device product:p model:Pixel_7 transport_id:291\n'
      'def unauthorized\n';
}

class _Adb extends DesktopAdb {
  List<DesktopDevice> present = [];
  Completer<void>? pendingFirstHandoff;
  final attempts = <DesktopDevice>[];

  @override
  Future<List<DesktopDevice>> devices() async => List.of(present);

  @override
  Future<void> handOff(DesktopDevice device, String token) async {
    attempts.add(device);
    if (attempts.length == 1 && pendingFirstHandoff != null) {
      await pendingFirstHandoff!.future;
    }
    throw StateError('Simulated companion unavailable');
  }
}

class _ForwardAdb extends DesktopAdb {
  final opened = <DesktopDevice>[];
  final removed = <(DesktopDevice, int)>[];

  @override
  Future<void> handOff(DesktopDevice device, String token) async {}

  @override
  Future<int> openPort(DesktopDevice device) async {
    opened.add(device);
    return 9400 + opened.length;
  }

  @override
  Future<void> closePort(DesktopDevice device, int port) async {
    removed.add((device, port));
  }
}

class _Store extends DesktopSnapshotStore {
  _Store() : super(directory: '.');

  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];

  @override
  Future<String?> loadAppearance() async => null;
}

Future<void> _advance(WidgetTester tester, Duration duration) async {
  await tester.pump(duration);
  await tester.pump(Duration.zero);
}

void main() {
  // 设备友好名解析会起一次带超时的 adb 调用，测试里关掉（否则留下待定计时器）。
  ViewFileApp.deviceLabelsDisabled = true;
  // 「上次用过的设备」会读本机文件；测试里关掉，保持「两台设备都要选」的预期。
  ViewFileApp.lastDeviceMemoryDisabled = true;
  test('ADB long listing preserves optional transport identity', () async {
    final devices = await _EnumerationAdb().devices();
    expect(devices.map((it) => it.serial), ['abc', 'def']);
    expect(devices.first.model, 'Pixel 7');
    expect(devices.first.transportId, 291);
    expect(devices.last.transportId, isNull);
    expect(devices.last.ready, isFalse);
  });

  test(
    'desktop companion reopens its forward on a new transport for the same serial',
    () async {
      final adb = _ForwardAdb();
      final sync = DesktopSync(adb);
      await sync.attach(_phoneA);
      await sync.attach(_phoneA);
      await sync.attach(_repluggedA);
      expect(adb.opened, [_phoneA, _repluggedA]);
      expect(adb.removed, [(_phoneA, 9401)]);
      expect(sync.device?.transportId, 11);
      await sync.close();
      expect(adb.removed.last, (_repluggedA, 9402));
    },
  );

  testWidgets(
    'new USB device advances from absent to authorization to handoff automatically',
    (tester) async {
      final adb = _Adb();
      await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
      await tester.pumpAndSettle();
      expect(adb.attempts, isEmpty);
      adb.present = [_pendingB];
      await _advance(tester, const Duration(milliseconds: 1250));
      expect(find.text('请在手机授权 USB 调试'), findsAtLeastNWidgets(1));
      expect(adb.attempts, isEmpty);
      adb.present = [_phoneB];
      await _advance(tester, const Duration(milliseconds: 1250));
      expect(adb.attempts, [_phoneB]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'discovery switches to the sole replacement even during an old handoff',
    (tester) async {
      final adb = _Adb()
        ..present = [_phoneA]
        ..pendingFirstHandoff = Completer<void>();
      await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
      await tester.pump();
      expect(adb.attempts, [_phoneA]);
      adb.present = [_phoneB];
      await _advance(tester, const Duration(seconds: 3));
      expect(find.textContaining('Phone B'), findsAtLeastNWidgets(1));
      expect(adb.attempts, [_phoneA]);
      adb.pendingFirstHandoff!.complete();
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(adb.attempts, [_phoneA, _phoneB]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'multiple ready devices require selection and a valid choice stays active',
    (tester) async {
      final adb = _Adb()..present = [_phoneA, _phoneB];
      await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
      await tester.pumpAndSettle();
      expect(find.text('请选择设备'), findsAtLeastNWidgets(1));
      expect(adb.attempts, isEmpty);
      adb.present = [_phoneA];
      await _advance(tester, const Duration(milliseconds: 1250));
      expect(adb.attempts, [_phoneA]);
      adb.present = [_phoneA, _phoneB];
      await _advance(tester, const Duration(seconds: 3));
      expect(adb.attempts, isNotEmpty);
      expect(
        adb.attempts.every((device) => device.serial == _phoneA.serial),
        isTrue,
      );
      adb.present = [];
      await _advance(tester, const Duration(seconds: 3));
      adb.present = [_phoneB];
      await _advance(tester, const Duration(milliseconds: 1250));
      expect(adb.attempts.last, _phoneB);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a manually selected device can await authorization beside another phone',
    (tester) async {
      final adb = _Adb()..present = [_phoneA, _pendingB];
      await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
      await tester.pumpAndSettle();
      expect(adb.attempts, [_phoneA]);
      await tester.tap(find.byTooltip('设备连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(VfMenuItem<String>, 'Phone B (b)'));
      await tester.pumpAndSettle();
      expect(find.text('请在手机授权 USB 调试'), findsAtLeastNWidgets(1));
      expect(adb.attempts, [_phoneA]);
      adb.present = [_phoneA, _phoneB];
      await _advance(tester, const Duration(milliseconds: 1250));
      expect(adb.attempts, [_phoneA, _phoneB]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
