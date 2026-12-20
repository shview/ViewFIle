import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

class DesktopDevice {
  const DesktopDevice(this.serial, this.model, this.state, {this.transportId});

  final String serial;
  final String model;
  final String state;
  final int? transportId;
  bool get ready => state == 'device';

  bool sameTransport(DesktopDevice other) =>
      serial == other.serial && transportId == other.transportId;
}

class DesktopCompanionMissing extends StateError {
  DesktopCompanionMissing() : super('手机已识别。请先安装支持桌面同步的 Android 版 ViewFile。');
}

class DesktopRename {
  const DesktopRename(this.from, this.to);
  final String from;
  final String to;
}

class DesktopDelete {
  const DesktopDelete(this.path, this.directory);
  final String path;
  final bool directory;
}

String _randomToken(int bytes) {
  final random = Random.secure();
  return List.generate(
    bytes,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String _quote(String value) => "'${value.replaceAll("'", r"'\''")}'";

String _localJoin(String a, String b) {
  final sep = Platform.pathSeparator;
  return a.endsWith(sep) ? '$a$b' : '$a$sep$b';
}

/// A download or upload in progress, so that closing the window can cut it
/// short and wait until its temporary files are gone.
class _Transfer {
  bool cancelled = false;
  final settled = Completer<void>();
}

class DesktopAdb {
  DesktopAdb({String? executable}) : executable = executable ?? _findAdb();
  final String executable;
  static const _shared = '/storage/emulated/0';

  // Every adb client this process started, and the ones moving file content.
  static final _processes = <Process>{};
  static final _transferProcesses = <Process>{};
  static final _transfers = <_Transfer>{};

  /// Cuts short the transfers that are still running and returns once each
  /// has removed its temporary files. The caller bounds the wait.
  static Future<void> cancelTransfers() async {
    final pending = _transfers.toList(growable: false);
    for (final transfer in pending) {
      transfer.cancelled = true;
    }
    for (final process in _transferProcesses.toList(growable: false)) {
      process.kill();
    }
    await Future.wait([
      for (final transfer in pending) transfer.settled.future,
    ]);
  }

  /// Ends the adb clients that are still running, such as one waiting on an
  /// adb server that no longer answers.
  static void terminateAll() {
    for (final process in _processes.toList(growable: false)) {
      process.kill();
    }
  }

  /// Time allowed for one transfer: the former ten minutes, plus a second per
  /// megabyte so that a multi-gigabyte job is not cut off. The ceiling keeps
  /// an adb that has stopped responding from holding a transfer forever.
  static Duration transferTimeout(int bytes) {
    final scaled =
        const Duration(minutes: 10) + Duration(seconds: bytes ~/ 1024 ~/ 1024);
    return scaled < _transferCeiling ? scaled : _transferCeiling;
  }

  static const _transferCeiling = Duration(hours: 12);

  static String _findAdb() {
    final env = Platform.environment;
    final executable = Platform.isWindows ? 'adb.exe' : 'adb';
    return adbCandidates(
          env: env,
          bundledDirectory: _executableDirectory(),
          executable: executable,
        ).where((value) => File(value).existsSync()).firstOrNull ??
        executable;
  }

  /// adb 的查找顺序。电脑上本来就有 adb（PATH 或 SDK）时优先用它：不同版本的 adb 客户端
  /// 会互相重启对方的 server，装完 ViewFile 之后别人的工程突然连不上，不值得。
  /// 随包自带的那份只是兜底，给没装 Platform Tools 的人用。
  static List<String> adbCandidates({
    required Map<String, String> env,
    String? bundledDirectory,
    String executable = 'adb.exe',
  }) {
    return [
      // 1. 用户指定
      env['VIEWFILE_ADB'],
      // 2. 系统 PATH
      ..._pathCandidates(env['PATH'], executable),
      // 3. Android SDK
      if (env['ANDROID_HOME'] case final sdk?)
        _localJoin(_localJoin(sdk, 'platform-tools'), executable),
      if (env['ANDROID_SDK_ROOT'] case final sdk?)
        _localJoin(_localJoin(sdk, 'platform-tools'), executable),
      if (env['LOCALAPPDATA'] case final local?)
        _localJoin(local, 'Android\\Sdk\\platform-tools\\adb.exe'),
      // 4. 随包自带（解压目录下的 adb\ 或 adb\platform-tools\）
      if (bundledDirectory != null)
        _localJoin(_localJoin(bundledDirectory, 'adb'), executable),
      if (bundledDirectory != null)
        _localJoin(_localJoin(_localJoin(bundledDirectory, 'adb'), 'platform-tools'), executable),
    ].whereType<String>().where((value) => value.trim().isNotEmpty).toList();
  }

  /// ViewFile.exe 所在目录，用来找随包自带的 adb。
  static String? _executableDirectory() {
    final path = Platform.resolvedExecutable;
    final index = path.lastIndexOf(Platform.pathSeparator);
    return index <= 0 ? null : path.substring(0, index);
  }

  static List<String> _pathCandidates(String? path, String executable) {
    if (path == null || path.isEmpty) return const [];
    final separator = Platform.isWindows ? ';' : ':';
    return [
      for (final part in path.split(separator))
        if (part.trim().isNotEmpty) _localJoin(part.trim(), executable),
    ];
  }

  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final serial = device?.serial;
    final command = [
      if (device?.transportId case final transport?) ...[
        '-t',
        '$transport',
      ] else if (serial != null) ...[
        '-s',
        serial,
      ],
      ...args,
    ];
    final Process process;
    try {
      process = await startProcess(executable, command);
    } on ProcessException catch (error) {
      throw StateError('ADB 无法启动。请安装 Platform Tools 或选择 adb.exe。\n$error');
    }
    _processes.add(process);
    if (_isTransfer(args)) _transferProcesses.add(process);
    try {
      final out = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final err = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final code = await process.exitCode.timeout(
        timeout,
        onTimeout: () {
          process.kill();
          throw StateError('ADB 响应超时。');
        },
      );
      final result = await out;
      final errors = await err;
      if (code != 0) {
        throw StateError(
          errors.trim().isNotEmpty
              ? errors.trim()
              : result.trim().isNotEmpty
              ? result.trim()
              : 'ADB 退出代码 $code。',
        );
      }
      return result;
    } finally {
      _processes.remove(process);
      _transferProcesses.remove(process);
    }
  }

  /// Starts one adb client. Tests substitute a controllable stand-in.
  Future<Process> startProcess(String executable, List<String> command) =>
      Process.start(executable, command, runInShell: false);

  static bool _isTransfer(List<String> args) =>
      args.first == 'pull' || args.first == 'push';

  /// Display names cached per serial: Xiaomi/Redmi advertise a code name in
  /// `adb devices` (e.g. 22041211AC) while the marketing name lives in
  /// ro.product.marketname (e.g. Redmi K50).
  final Map<String, String> _friendlyNames = {};

  Future<String> friendlyName(DesktopDevice device) async {
    final fallback = device.model;
    if (device.state != 'device') return fallback;
    final cached = _friendlyNames[device.serial];
    if (cached != null) return cached;
    for (final prop in const [
      'ro.product.marketname',
      'ro.product.odm.marketname',
      'ro.product.vendor.marketname',
    ]) {
      try {
        final value = (await run(
          ['shell', 'getprop', prop],
          device: device,
          timeout: const Duration(seconds: 3),
        )).trim();
        if (value.isNotEmpty) {
          _friendlyNames[device.serial] = value;
          return value;
        }
      } catch (_) {
        // Missing property: try the next one, then fall back to the adb model.
      }
    }
    _friendlyNames[device.serial] = fallback;
    return fallback;
  }
  Future<List<DesktopDevice>> devices() async {
    final result = await run([
      'devices',
      '-l',
    ], timeout: const Duration(seconds: 5));
    final rows = <DesktopDevice>[];
    for (final line in const LineSplitter().convert(result)) {
      final value = line.trim();
      if (value.isEmpty ||
          value.startsWith('List of devices') ||
          value.startsWith('*')) {
        continue;
      }
      final words = value.split(RegExp(r'\s+'));
      if (words.length < 2) continue;
      final model = words
          .where((word) => word.startsWith('model:'))
          .firstOrNull;
      final transport = words
          .where((word) => word.startsWith('transport_id:'))
          .firstOrNull;
      rows.add(
        DesktopDevice(
          words[0],
          model?.substring(6).replaceAll('_', ' ') ?? '安卓设备',
          words[1],
          transportId: transport == null
              ? null
              : int.tryParse(transport.substring(13)),
        ),
      );
    }
    return rows;
  }

  Future<void> handOff(DesktopDevice device, String token) async {
    if (!device.ready) throw StateError('请先在手机上授权 USB 调试。');
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(token)) {
      throw ArgumentError('连接令牌格式有误。');
    }
    final String result;
    try {
      result = await run([
        'shell',
        'am',
        'start',
        '-n',
        'com.viewfile.viewfile/.MainActivity',
        '--es',
        'viewfile_desktop_token',
        token,
      ], device: device);
    } on StateError catch (error) {
      if (error.message.contains('Error type 3')) {
        throw DesktopCompanionMissing();
      }
      rethrow;
    }
    if (result.contains('Error type 3')) throw DesktopCompanionMissing();
    if (result.split('\n').any((line) => line.startsWith('Error'))) {
      throw StateError('无法启动手机上的 ViewFile。$result');
    }
  }

  /// 让手机上的 `127.0.0.1:<port>` 指向电脑上的同一个端口（`adb reverse`）。
  ///
  /// 应用连 shell 身份进程会被 SELinux 拒，但 adbd 建的反向端口是允许的 —— 桌面中转
  /// 方案就靠这条：手机把只读命令发到本机回环，电脑执行后回传。
  Future<void> reverse(DesktopDevice device, int port) async {
    await run(['reverse', 'tcp:$port', 'tcp:$port'], device: device);
  }

  Future<void> reverseRemove(DesktopDevice device, int port) async {
    await run(['reverse', '--remove', 'tcp:$port'], device: device);
  }

  /// 当前设备上有效的反向转发端口（`adb reverse --list` 里解析）。
  Future<List<int>> reversePorts(DesktopDevice device) async {
    final output = await run(['reverse', '--list'], device: device);
    return output
        .split('\n')
        .map((line) => RegExp(r'^.*tcp:(\d+) tcp:(\d+)').firstMatch(line.trim()))
        .whereType<RegExpMatch>()
        .map((match) => int.tryParse(match.group(1)!))
        .whereType<int>()
        .toList(growable: false);
  }
  Future<int> openPort(DesktopDevice device) async {
    final output = await run([
      'forward',
      '--no-rebind',
      'tcp:0',
      'localabstract:viewfile.desktop.v1',
    ], device: device);
    final port = int.tryParse(output.trim());
    if (port == null || port <= 0 || port > 65535) {
      throw const FormatException('ADB 未返回有效的转发端口。');
    }
    return port;
  }

  Future<void> closePort(DesktopDevice device, int port) async {
    await run(
      ['forward', '--remove', 'tcp:$port'],
      device: device,
      timeout: const Duration(seconds: 4),
    );
  }

  static bool canWrite(String path) =>
      path.startsWith('$_shared/') && _canonical(path);

  static bool _canonical(String path) =>
      path.startsWith('/') &&
      !path.contains('\u0000') &&
      path
          .substring(1)
          .split('/')
          .every((s) => s.isNotEmpty && s != '.' && s != '..');

  static String _sharedPath(String path, {bool allowRoot = false}) {
    if ((allowRoot && path == _shared) || canWrite(path)) return path;
    throw ArgumentError('此操作仅支持内部共享存储中的文件或目录。');
  }

  static String _name(String path) => path.substring(path.lastIndexOf('/') + 1);
  static String _parent(String path) =>
      path.substring(0, path.lastIndexOf('/'));
  static String _noExisting(String target) =>
      '[ ! -e $target ] && [ ! -L $target ]';

  /// 预览用：读取远程文件的前 [maxBytes] 字节。文本预览只取开头，不整份下载。
  ///
  /// 普通用户能读的路径直接读；只有 root 才能读的（`/data/data` 等）会再用 `su`
  /// 试一次，两次都失败就把后一次的原因抛回去。走 `exec-out` 而不是 `shell`，
  /// 免得伪终端把控制字符吃掉。
  Future<String> readHeadText(
    DesktopDevice device,
    String path,
    int maxBytes, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!_canonical(path)) throw ArgumentError('路径不合法，无法预览。');
    if (maxBytes <= 0) throw ArgumentError('读取长度必须为正。');
    final command = 'head -c $maxBytes ${_quote(path)}';
    try {
      return await run(['exec-out', command], device: device, timeout: timeout);
    } on StateError {
      return run(
        ['exec-out', 'su -c ${_quote(command)}'],
        device: device,
        timeout: timeout,
      );
    }
  }

  /// Downloads [path] into [localDirectory] under a temporary name first, so
  /// that an interrupted transfer never leaves a partial file behind.
  /// [bytes] is the expected size; it sets the time allowed.
  Future<void> pull(
    DesktopDevice device,
    String path,
    String localDirectory, {
    required bool directory,
    int bytes = 0,
  }) async {
    final remote = _sharedPath(path);
    final name = _name(remote);
    if (Platform.isWindows &&
        (RegExp(r'[<>:"/\\|?*\x00-\x1F]|[. ]$').hasMatch(name) ||
            RegExp(
              r'^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
              caseSensitive: false,
            ).hasMatch(name))) {
      throw ArgumentError('该名称不能保存到 Windows。请先修改手机上的文件名。');
    }
    final destination = _localJoin(localDirectory, name);
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('电脑上已有同名文件或目录。');
    }
    final staging = _localJoin(localDirectory, '.viewfile-${_randomToken(16)}');
    final transfer = _Transfer();
    _transfers.add(transfer);
    try {
      // Nothing starts once closing the window has cut the transfer short.
      if (transfer.cancelled) throw StateError('传输已取消。');
      await run(
        ['pull', remote, staging],
        device: device,
        timeout: transferTimeout(bytes),
      );
      // A download cut short by closing the window never reaches its name.
      if (transfer.cancelled) throw StateError('传输已取消。');
      if (directory) {
        if (await FileSystemEntity.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw StateError('电脑上已有同名文件或目录。');
        }
        await Directory(staging).rename(destination);
      } else {
        // create(exclusive) claims the final name without touching a file
        // that appeared meanwhile; the copy below fills it.
        await File(destination).create(exclusive: true);
        final file = await File(destination).open(mode: FileMode.writeOnly);
        var complete = false;
        try {
          await for (final chunk in File(staging).openRead()) {
            if (transfer.cancelled) throw StateError('传输已取消。');
            await file.writeFrom(chunk);
          }
          await file.flush();
          complete = true;
        } finally {
          await file.close();
          // A cut-off copy leaves a half-written file under the final name.
          if (!complete) await File(destination).delete();
        }
      }
    } finally {
      try {
        final type = await FileSystemEntity.type(staging, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          await Directory(staging).delete(recursive: true);
        } else if (type == FileSystemEntityType.file) {
          await File(staging).delete();
        }
      } finally {
        _transfers.remove(transfer);
        transfer.settled.complete();
      }
    }
  }

  /// Uploads [localFile] into [remoteFolder] under a temporary name on the
  /// phone first, so that an interrupted transfer never replaces a file.
  Future<void> push(
    DesktopDevice device,
    String localFile,
    String remoteFolder,
  ) async {
    final folder = _sharedPath(remoteFolder, allowRoot: true);
    final name = File(localFile).uri.pathSegments.last;
    final destination = _quote(_sharedPath('$folder/$name'));
    final staging = '$folder/.viewfile-${_randomToken(16)}';
    final remote = _quote(staging);
    final bytes = await File(localFile).length();
    final transfer = _Transfer();
    _transfers.add(transfer);
    try {
      await run([
        'shell',
        "${_noExisting(destination)} || { echo '目标已存在。' >&2; exit 17; }",
      ], device: device);
      if (transfer.cancelled) throw StateError('传输已取消。');
      await run(
        ['push', localFile, staging],
        device: device,
        timeout: transferTimeout(bytes),
      );
      // An upload cut short by closing the window never reaches its name.
      if (transfer.cancelled) throw StateError('传输已取消。');
      await _move(device, staging, '$folder/$name');
    } finally {
      try {
        await run(['shell', 'rm -f $remote'], device: device);
      } catch (_) {
        // The device may disconnect during an upload.
      } finally {
        _transfers.remove(transfer);
        transfer.settled.complete();
      }
    }
  }

  Future<void> rename(DesktopDevice device, List<DesktopRename> changes) async {
    final from = <String>{};
    final to = <String>{};
    for (final change in changes) {
      _sharedPath(change.from);
      _sharedPath(change.to);
      if (_parent(change.from) != _parent(change.to) ||
          !from.add(change.from) ||
          !to.add(change.to)) {
        throw ArgumentError('重命名目标必须唯一并位于原目录中。');
      }
    }
    if (from.intersection(to).isNotEmpty) {
      throw ArgumentError('批量重命名的原名称和新名称发生冲突。');
    }
    for (final path in from) {
      var parent = _parent(path);
      while (parent.length > _shared.length) {
        if (from.contains(parent)) throw ArgumentError('请分别重命名父目录和子目录。');
        parent = _parent(parent);
      }
    }
    for (final part in _shellBatches(
      changes.map((change) {
        final source = _quote(change.from);
        final target = _quote(change.to);
        return "([ -e $source ] || [ -L $source ]) && ${_noExisting(target)} || "
            "{ echo '源或目标文件已发生变化。' >&2; exit 17; }";
      }),
    )) {
      await run(['shell', part], device: device);
    }
    final completed = <DesktopRename>[];
    try {
      for (final change in changes) {
        await _move(device, change.from, change.to);
        completed.add(change);
      }
    } catch (_) {
      for (final change in completed.reversed) {
        try {
          await _move(device, change.to, change.from);
        } catch (_) {
          throw StateError('重命名中断且部分名称无法恢复，请在手机上核对结果。');
        }
      }
      rethrow;
    }
  }

  Future<void> _move(DesktopDevice device, String before, String after) async {
    final source = _quote(before);
    final target = _quote(after);
    await run([
      'shell',
      "mv -nT $source $target && ${_noExisting(source)} || "
          "{ echo '目标文件已存在或源文件已改变。' >&2; exit 17; }",
    ], device: device);
  }

  Future<void> delete(DesktopDevice device, List<DesktopDelete> entries) async {
    final dirs = <String>{
      for (final entry in entries)
        if (entry.directory) entry.path,
    };
    final rows = <String>[];
    for (final entry in entries) {
      final path = _sharedPath(entry.path);
      var parent = _parent(path);
      var covered = false;
      while (parent.length > _shared.length) {
        if (dirs.contains(parent)) {
          covered = true;
          break;
        }
        parent = _parent(parent);
      }
      if (!covered) {
        // An entry that is already gone counts as deleted; set -e would
        // otherwise stop here and leave the rest of the batch untouched.
        final quoted = _quote(path);
        rows.add(
          'rm ${entry.directory ? '-r ' : ''}$quoted 2>/dev/null || '
          '[ ! -e $quoted ] || exit 17',
        );
      }
    }
    for (final part in _shellBatches(rows)) {
      await run(
        ['shell', part],
        device: device,
        timeout: const Duration(minutes: 5),
      );
    }
  }

  static Iterable<String> _shellBatches(Iterable<String> lines) sync* {
    var buffer = StringBuffer('set -e\n');
    for (final line in lines) {
      if (buffer.length + line.length > 12000 && buffer.length > 7) {
        yield buffer.toString();
        buffer = StringBuffer('set -e\n');
      }
      buffer.writeln(line);
    }
    if (buffer.length > 7) yield buffer.toString();
  }
}
