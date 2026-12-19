import 'dart:io';

import 'adb.dart';

/// 「ADB 授权」通道的桌面侧接线。
///
/// 目标：**没有 root、也没装 Shizuku** 的手机，也能让应用以 shell（uid 2000）身份读
/// `/data/media/0`、`/data/local/tmp`、`Android/data` —— 效果对标 Shizuku 的「ADB 授权」，
/// 并且到手机重启之前一直有效。
///
/// 做法：
///  1. 从已安装的应用目录里 `adb exec-out cat` 取出 `libvfwatch.so`（shell 身份可读
///     `/data/app/.../lib/<abi>/`，实测可行）；
///  2. `adb push` 到 `/data/local/tmp/vfwatch-adb` 并 `chmod 755`；
///  3. 用 `--ping` 探活：通了就什么都不做（守护进程会一直跑到重启）；
///  4. 没通就 `setsid /data/local/tmp/vfwatch-adb --serve &` 拉起来，再重试探活几次。
///
/// 失败一律返回可读原因（例如应用没装、ABI 目录不存在、shell 不允许常驻进程），
/// 交给界面显示；**不改手机上的任何设置、不申请额外权限**。
enum AdbPrivilegeState { disabled, enabled, failed }

class AdbPrivilegeStatus {
  const AdbPrivilegeStatus(this.state, {this.reason});

  final AdbPrivilegeState state;

  /// 失败原因（中文，给界面直接显示）。
  final String? reason;

  /// 界面上的一行说明。
  String get label => switch (state) {
    AdbPrivilegeState.enabled => '已启用（shell 身份，重启前有效）',
    AdbPrivilegeState.disabled => '未启用',
    AdbPrivilegeState.failed => '启动失败：${reason ?? '未知原因'}',
  };
}

/// `ro.product.cpu.abi` → 安装目录里的 ABI 子目录名（`arm64-v8a` → `arm64`）。
String libDirForAbi(String abi) {
  final value = abi.trim().toLowerCase();
  if (value.startsWith('arm64')) return 'arm64';
  if (value.startsWith('armeabi') || value == 'arm') return 'arm';
  return value.isEmpty ? 'arm64' : value;
}

/// 已安装应用目录里的原生库路径：`/data/app/~~x==/pkg-y==/base.apk` →
/// `/data/app/~~x==/pkg-y==/lib/arm64/libvfwatch.so`。
String nativeLibraryPath(String baseApkPath, String abi) {
  final directory = baseApkPath.endsWith('/base.apk')
      ? baseApkPath.substring(0, baseApkPath.length - '/base.apk'.length)
      : baseApkPath.substring(0, baseApkPath.lastIndexOf('/'));
  return '$directory/lib/${libDirForAbi(abi)}/libvfwatch.so';
}

/// 探活命令：守护进程在的话打印 PONG 并以 0 退出。
String pingCommand(String remotePath) => '$remotePath --ping';

/// 拉起守护进程：脱离 adb 会话，标准输入输出全部丢掉，失败也不影响 shell。
String startDaemonCommand(String remotePath) =>
    'setsid $remotePath --serve </dev/null >/dev/null 2>&1 & echo started';

const defaultRemotePath = '/data/local/tmp/vfwatch-adb';

class AdbPrivilege {
  AdbPrivilege._();

  /// 每次连接设备后调用；幂等（守护进程已经在跑就直接返回 cached 状态）。
  static Future<AdbPrivilegeStatus> ensure({
    required DesktopAdb adb,
    required DesktopDevice device,
    String remotePath = defaultRemotePath,
    int attempts = 6,
    Duration retryDelay = const Duration(milliseconds: 250),
    Future<List<int>> Function(String remotePath)? readLibrary,
  }) async {
    try {
      if (await _ping(adb, device, remotePath)) {
        return const AdbPrivilegeStatus(AdbPrivilegeState.enabled);
      }
      final abi = await _firstNonEmpty(
        adb,
        device,
        const ['shell', 'getprop', 'ro.product.cpu.abi'],
      );
      if (abi == null) {
        return const AdbPrivilegeStatus(
          AdbPrivilegeState.failed,
          reason: '读不到手机 ABI（ro.product.cpu.abi）',
        );
      }
      final apkPath = await _firstNonEmpty(
        adb,
        device,
        const ['shell', 'pm', 'path', 'com.viewfile.viewfile'],
      );
      if (apkPath == null || !apkPath.startsWith('package:')) {
        return const AdbPrivilegeStatus(
          AdbPrivilegeState.failed,
          reason: '手机上没找到 ViewFile（pm path 没有返回包路径）',
        );
      }
      final library = nativeLibraryPath(
        apkPath.substring('package:'.length).trim(),
        abi,
      );
      final bytes = readLibrary != null
          ? await readLibrary(library)
          : await _readRemoteBytes(adb, device, library);
      if (bytes.isEmpty) {
        return AdbPrivilegeStatus(
          AdbPrivilegeState.failed,
          reason: '取不到原生库（$library 为空）',
        );
      }
      await _install(adb, device, library, bytes, remotePath);
      await adb.run(['shell', startDaemonCommand(remotePath)], device: device);
      for (var attempt = 0; attempt < attempts; attempt++) {
        await Future<void>.delayed(retryDelay);
        if (await _ping(adb, device, remotePath)) {
          return const AdbPrivilegeStatus(AdbPrivilegeState.enabled);
        }
      }
      return const AdbPrivilegeStatus(
        AdbPrivilegeState.failed,
        reason: '守护进程启动了但探活没有回应（可能被系统限制常驻进程）',
      );
    } on StateError catch (error) {
      return AdbPrivilegeStatus(AdbPrivilegeState.failed, reason: error.message);
    } on Object catch (error) {
      return AdbPrivilegeStatus(AdbPrivilegeState.failed, reason: '$error');
    }
  }

  static Future<bool> _ping(
    DesktopAdb adb,
    DesktopDevice device,
    String remotePath,
  ) async {
    try {
      final out = await adb.run(
        ['shell', pingCommand(remotePath)],
        device: device,
        timeout: const Duration(seconds: 6),
      );
      return out.contains('PONG');
    } on Object {
      return false;
    }
  }

  static Future<String?> _firstNonEmpty(
    DesktopAdb adb,
    DesktopDevice device,
    List<String> args,
  ) async {
    try {
      final out = (await adb.run(args, device: device)).trim();
      return out.isEmpty ? null : out.split('\n').first.trim();
    } on Object {
      return null;
    }
  }

  /// 用 `adb exec-out cat` 取二进制；不能走 `DesktopAdb.run`（它按 UTF-8 解码）。
  static Future<List<int>> _readRemoteBytes(
    DesktopAdb adb,
    DesktopDevice device,
    String remotePath,
  ) async {
    final process = await adb.startProcess(adb.executable, [
      '-s',
      device.serial,
      'exec-out',
      'cat',
      remotePath,
    ]);
    final bytes = <int>[];
    await for (final chunk in process.stdout) {
      bytes.addAll(chunk);
    }
    final code = await process.exitCode;
    if (code != 0) {
      throw StateError('读取手机上的原生库失败（rc=$code）：$remotePath');
    }
    return bytes;
  }

  static Future<void> _install(
    DesktopAdb adb,
    DesktopDevice device,
    String source,
    List<int> bytes,
    String remotePath,
  ) async {
    final temporary = File(
      '${Directory.systemTemp.path}\\viewfile-adb-'
      '${DateTime.now().microsecondsSinceEpoch}.so',
    );
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      await adb.run(['push', temporary.path, remotePath], device: device);
      await adb.run(['shell', 'chmod 755 $remotePath'], device: device);
      final expected = await adb.run(['shell', 'wc -c $remotePath'], device: device);
      if (!expected.contains('${bytes.length}')) {
        throw StateError('推送后的文件长度不符（期望 ${bytes.length}，实际 ${expected.trim()}）');
      }
    } finally {
      try {
        await temporary.delete();
      } on Object {
        // 临时文件删不掉不影响结果。
      }
    }
  }
}
