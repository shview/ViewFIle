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

class DesktopAdb {
  DesktopAdb({String? executable}) : executable = executable ?? _findAdb();
  final String executable;
  static const _shared = '/storage/emulated/0';

  static String _findAdb() {
    final env = Platform.environment;
    final executable = Platform.isWindows ? 'adb.exe' : 'adb';
    return [
              env['VIEWFILE_ADB'],
              if (env['ANDROID_HOME'] case final sdk?)
                _localJoin(_localJoin(sdk, 'platform-tools'), executable),
              if (env['ANDROID_SDK_ROOT'] case final sdk?)
                _localJoin(_localJoin(sdk, 'platform-tools'), executable),
              if (env['LOCALAPPDATA'] case final local?)
                _localJoin(local, 'Android\\Sdk\\platform-tools\\adb.exe'),
              if (Platform.isWindows)
                '${env['SystemDrive'] ?? 'C:'}\\platform-tools\\adb.exe',
            ]
            .whereType<String>()
            .where((value) => File(value).existsSync())
            .firstOrNull ??
        executable;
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
      process = await Process.start(executable, command, runInShell: false);
    } on ProcessException catch (error) {
      throw StateError('ADB 无法启动。请安装 Platform Tools 或选择 adb.exe。\n$error');
    }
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

  Future<void> pull(
    DesktopDevice device,
    String path,
    String localDirectory, {
    required bool directory,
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
    try {
      await run(
        ['pull', remote, staging],
        device: device,
        timeout: const Duration(minutes: 10),
      );
      if (directory) {
        if (await FileSystemEntity.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw StateError('电脑上已有同名文件或目录。');
        }
        await Directory(staging).rename(destination);
      } else {
        final file = await File(destination).create(exclusive: true);
        try {
          await File(staging).openRead().pipe(file.openWrite());
        } catch (_) {
          await file.delete();
          rethrow;
        }
      }
    } finally {
      final type = await FileSystemEntity.type(staging, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await Directory(staging).delete(recursive: true);
      } else if (type == FileSystemEntityType.file) {
        await File(staging).delete();
      }
    }
  }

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
    try {
      await run([
        'shell',
        "${_noExisting(destination)} || { echo '目标已存在。' >&2; exit 17; }",
      ], device: device);
      await run(
        ['push', localFile, staging],
        device: device,
        timeout: const Duration(minutes: 10),
      );
      await _move(device, staging, '$folder/$name');
    } finally {
      try {
        await run(['shell', 'rm -f $remote'], device: device);
      } catch (_) {
        // The device may disconnect during an upload.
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
