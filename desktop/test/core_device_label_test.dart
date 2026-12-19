import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

/// 设备显示名：Xiaomi/Redmi 在 `adb devices` 里报的是代号（22041211AC），
/// 友好名在 ro.product.marketname（Redmi K50）。这条测试钉住三种情况：
/// 有市场名就用它、没有就退回 adb 报的 model、同一个设备只查一次。
class _FakeAdb extends DesktopAdb {
  _FakeAdb(this.props);

  final Map<String, String> props;
  final List<List<String>> calls = [];

  @override
  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    calls.add(args);
    return props[args.last] ?? '';
  }
}

void main() {
  const device = DesktopDevice('VGJFE67XY9KVRGQG', '22041211AC', 'device');

  test('uses the marketing name when the device reports one', () async {
    final adb = _FakeAdb({'ro.product.marketname': 'Redmi K50'});
    expect(await adb.friendlyName(device), 'Redmi K50');
    expect(adb.calls.single, ['shell', 'getprop', 'ro.product.marketname']);
  });

  test('falls back to the adb model when no property is set', () async {
    final adb = _FakeAdb(const {});
    expect(await adb.friendlyName(device), '22041211AC');
    expect(
      adb.calls.map((args) => args.last),
      ['ro.product.marketname', 'ro.product.odm.marketname', 'ro.product.vendor.marketname'],
    );
  });

  test('caches per serial so polling does not re-query', () async {
    final adb = _FakeAdb({'ro.product.odm.marketname': 'Redmi K50'});
    expect(await adb.friendlyName(device), 'Redmi K50');
    expect(await adb.friendlyName(device), 'Redmi K50');
    expect(adb.calls.length, 2, reason: '两个属性查一次就够，缓存后不再查');
  });

  test('offline devices keep their reported model', () async {
    final adb = _FakeAdb({'ro.product.marketname': 'Redmi K50'});
    const offline = DesktopDevice('x', '22041211AC', 'offline');
    expect(await adb.friendlyName(offline), '22041211AC');
    expect(adb.calls, isEmpty);
  });
}
