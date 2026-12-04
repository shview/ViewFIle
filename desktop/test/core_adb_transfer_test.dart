import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

const _phone = DesktopDevice('serial', 'Phone', 'device');
const _shared = '/storage/emulated/0/Download';

/// An adb client that does what a test scripts and can be killed.
class _Client implements Process {
  _Client(this.command);

  final List<String> command;
  final exited = Completer<int>();
  var killed = false;

  /// The path a pull writes to.
  String get staging => command.last;

  @override
  int get pid => 0;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('no input');
  @override
  Future<int> get exitCode => exited.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!exited.isCompleted) exited.complete(1);
    return true;
  }
}

/// Real command handling over stand-in clients, so that killing one is seen.
class _Adb extends DesktopAdb {
  _Adb() : super(executable: 'adb-stand-in');

  final clients = <_Client>[];
  void Function(_Client client) onClient = (client) => client.exited.complete(0);

  _Client? get transfer =>
      clients.where((client) => client.command[2] == 'pull').firstOrNull;

  @override
  Future<Process> startProcess(String executable, List<String> command) async {
    final client = _Client(command);
    clients.add(client);
    onClient(client);
    return client;
  }
}

/// Records the commands and answers them as scripted.
class _ScriptedAdb extends DesktopAdb {
  final commands = <(List<String>, Duration)>[];
  Future<String> Function(List<String> args)? reply;

  @override
  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) {
    commands.add((args, timeout));
    return (reply ?? (_) async => '')(args);
  }
}

Future<Directory> _scratch() async {
  final directory = await Directory.systemTemp.createTemp('viewfile-adb-');
  addTearDown(() => directory.delete(recursive: true));
  return directory;
}

Future<_Client> _started(_Adb adb) async {
  while (adb.transfer == null) {
    await Future<void>.delayed(Duration.zero);
  }
  return adb.transfer!;
}

Future<void> _expectStateError(Future<void> transfer) =>
    expectLater(transfer, throwsA(isA<StateError>()));

void main() {
  test('the time allowed for a transfer grows with its size, up to a ceiling', () {
    const megabyte = 1024 * 1024;
    expect(DesktopAdb.transferTimeout(0), const Duration(minutes: 10));
    expect(
      DesktopAdb.transferTimeout(100 * megabyte),
      const Duration(minutes: 10) + const Duration(seconds: 100),
    );
    expect(
      DesktopAdb.transferTimeout(4096 * megabyte),
      const Duration(minutes: 10) + const Duration(seconds: 4096),
    );
    expect(DesktopAdb.transferTimeout(1 << 50), const Duration(hours: 12));
  });

  test('an upload stages on the phone, moves on success and takes its size', () async {
    final scratch = await _scratch();
    final local = File('${scratch.path}${Platform.pathSeparator}报告 1.txt');
    await local.writeAsString('hello');
    final adb = _ScriptedAdb();
    await adb.push(_phone, local.path, _shared);
    final staging = adb.commands[1].$1[2];
    expect(adb.commands.map((command) => command.$1), [
      [
        'shell',
        "[ ! -e '$_shared/报告 1.txt' ] && [ ! -L '$_shared/报告 1.txt' ] || "
            "{ echo '目标已存在。' >&2; exit 17; }",
      ],
      ['push', local.path, staging],
      [
        'shell',
        "mv -nT '$staging' '$_shared/报告 1.txt' && [ ! -e '$staging' ] && "
            "[ ! -L '$staging' ] || "
            "{ echo '目标文件已存在或源文件已改变。' >&2; exit 17; }",
      ],
      ['shell', "rm -f '$staging'"],
    ]);
    expect(
      staging,
      matches(RegExp(r'^/storage/emulated/0/Download/\.viewfile-[0-9a-f]{32}$')),
    );
    // Only the upload itself gets the time that scales with the file.
    expect(adb.commands[1].$2, DesktopAdb.transferTimeout(5));
    expect(adb.commands.skip(1).map((command) => command.$2).toSet(), {
      DesktopAdb.transferTimeout(5),
      const Duration(seconds: 12),
    });
  });

  test('a failed upload removes its temporary name, quoted for the shell', () async {
    final scratch = await _scratch();
    final local = File('${scratch.path}${Platform.pathSeparator}note.txt');
    await local.writeAsString('note');
    final adb = _ScriptedAdb()
      ..reply = (args) async {
        if (args.first == 'push') throw StateError('adb: connection reset');
        return '';
      };
    await _expectStateError(adb.push(_phone, local.path, "/storage/emulated/0/Bob's"));
    final staging = adb.commands[1].$1[2];
    expect(staging, startsWith("/storage/emulated/0/Bob's/.viewfile-"));
    expect(adb.commands.last.$1, [
      'shell',
      "rm -f '/storage/emulated/0/Bob'\\''s/.viewfile-${staging.split('.viewfile-')[1]}'",
    ]);
  });

  test('a failed download removes its partial file', () async {
    final scratch = await _scratch();
    final adb = _ScriptedAdb()
      ..reply = (args) async {
        File(args[2]).writeAsStringSync('half of the video');
        throw StateError('adb: connection reset');
      };
    await _expectStateError(
      adb.pull(_phone, '$_shared/holiday.mp4', scratch.path, directory: false),
    );
    expect(adb.commands.single.$1.take(2), ['pull', '$_shared/holiday.mp4']);
    expect(adb.commands.single.$2, const Duration(minutes: 10));
    expect(scratch.listSync(), isEmpty);
  });

  test('a download never touches a file that is already at its name', () async {
    final scratch = await _scratch();
    final existing = File('${scratch.path}${Platform.pathSeparator}holiday.mp4');
    await existing.writeAsString('concerned original');
    var adb = _ScriptedAdb();
    await _expectStateError(
      adb.pull(_phone, '$_shared/holiday.mp4', scratch.path, directory: false),
    );
    expect(adb.commands, isEmpty);

    // The same name turns up while adb is still pulling.
    await existing.delete();
    adb = _ScriptedAdb()
      ..reply = (args) async {
        await existing.writeAsString('arrived meanwhile');
        File(args[2]).writeAsStringSync('the download');
        return '';
      };
    await expectLater(
      adb.pull(_phone, '$_shared/holiday.mp4', scratch.path, directory: false),
      throwsA(isA<FileSystemException>()),
    );
    expect(await existing.readAsString(), 'arrived meanwhile');
    expect(scratch.listSync().map((entry) => entry.path), [existing.path]);
  });

  test('cancelling a download ends its adb client and leaves nothing', () async {
    final scratch = await _scratch();
    final adb = _Adb()..onClient = (_) {};
    final download = _expectStateError(
      adb.pull(_phone, '$_shared/holiday.mp4', scratch.path, directory: false),
    );
    final client = await _started(adb);
    // Half of the file has arrived under the temporary name.
    File(client.staging).writeAsStringSync('half of the video');

    await DesktopAdb.cancelTransfers();
    await download;
    expect(client.killed, isTrue);
    expect(scratch.listSync(), isEmpty);
  });

  test('cancelling a folder download removes the partial folder', () async {
    final scratch = await _scratch();
    final adb = _Adb()..onClient = (_) {};
    final download = _expectStateError(
      adb.pull(_phone, '$_shared/Holiday', scratch.path, directory: true),
    );
    final client = await _started(adb);
    Directory(client.staging).createSync();
    File('${client.staging}${Platform.pathSeparator}day1.mp4').writeAsStringSync(
      'part',
    );

    await DesktopAdb.cancelTransfers();
    await download;
    expect(client.killed, isTrue);
    expect(scratch.listSync(), isEmpty);
  });

  test(
    'a download cut while it is copied to its name leaves no half-written file',
    () async {
      final scratch = await _scratch();
      final adb = _Adb()
        ..onClient = (client) async {
          await File(client.staging).writeAsBytes(Uint8List(16 << 20));
          client.exited.complete(0);
        };
      final download = _expectStateError(
        adb.pull(_phone, '$_shared/holiday.mp4', scratch.path, directory: false),
      );
      final client = await _started(adb);
      await client.exited.future;
      await Future<void>.delayed(const Duration(milliseconds: 5));

      await DesktopAdb.cancelTransfers();
      await download;
      // adb had delivered; the copy to the final name was cut short.
      expect(client.killed, isFalse);
      expect(scratch.listSync(), isEmpty);
    },
  );
}
