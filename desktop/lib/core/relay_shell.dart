import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'adb.dart';

/// 桌面中转的 `shell` 动作：手机把**只读**命令发过来，这里用 `adb shell` 执行后回传。
///
/// 这是「没有 root、也没装 Shizuku」的手机拿到 shell（uid 2000）权限的唯一稳定通道：
/// 应用连不上任何 shell 进程（抽象 socket 与回环 TCP 都被 SELinux 拒），但 adbd 建的
/// 反向端口是允许的（`adb reverse`），于是命令绕到电脑上执行。
///
/// 安全边界全在 [readonlyShellRejection]：只跑读命令，拒绝重定向/后台/子 shell/换行，
/// 并且命令里必须出现至少一个只读动词。宁可拒掉一条能过的命令，也不要放过一条能写的。
/// 出现在命令里就拒绝：重定向、后台、子 shell、换行、命令替换。
const _forbiddenSequences = <String, String>{
  '>': '重定向（>）',
  '<': '输入重定向（<）',
  '&': '后台/串联（&）',
  '`': '反引号命令替换',
  r'$(': r'命令替换 $(',
  r'${': r'变量展开 ${',
  '\n': '换行（多条命令请用 ; 分隔在同一条里）',
  '\r': '回车',
};

/// 只要出现这些词就拒绝：任何能改文件、改系统状态的东西。
const _writableVerbs = <String>{
  'rm', 'rmdir', 'mv', 'cp', 'dd', 'ln', 'chmod', 'chown', 'chgrp', 'mkdir',
  'touch', 'truncate', 'tee', 'shred', 'install', 'uninstall', 'pm', 'cmd',
  'settings', 'am', 'svc', 'mount', 'umount', 'reboot', 'kill', 'killall',
  'pkill', 'setprop', 'sync', 'mkfs', 'restorecon', 'applypatch', 'flash',
};

/// 命令里必须至少有一个只读动词，否则肯定不是我们要跑的那类命令。
const _readVerbs = <String>{
  'ls', 'find', 'stat', 'wc', 'cat', 'head', 'tail', 'printf', 'echo', 'du',
  'df', 'id', 'getprop', 'grep', 'readlink', 'realpath', 'test',
};

final _commandMaxBytes = 96 * 1024;

/// 返回 `null` 表示允许；否则是给用户看的中文原因。
String? readonlyShellRejection(String command) {
  if (command.trim().isEmpty) return '命令为空。';
  if (utf8.encode(command).length > _commandMaxBytes) {
    return '命令过长（超过 ${_commandMaxBytes ~/ 1024} KB）。';
  }
  for (final entry in _forbiddenSequences.entries) {
    if (command.contains(entry.key)) return '命令包含${entry.value}，已拒绝。';
  }
  final tokens = _commandTokens(command);
  for (final token in tokens) {
    if (_writableVerbs.contains(_basename(token))) {
      return '命令包含非只读操作（${_basename(token)}），已拒绝。';
    }
  }
  final hasReadVerb = tokens.any((token) => _readVerbs.contains(_basename(token)));
  if (!hasReadVerb) return '命令里没有可识别的只读操作（ls/find/stat/cat …），已拒绝。';
  return null;
}

/// 按空白与 shell 分隔符切词，去掉引号，供上面的白名单判定使用。
List<String> _commandTokens(String command) {
  final cleaned = command.replaceAll(RegExp(r'''["']'''), ' ');
  return cleaned
      .split(RegExp(r'''[\s;|(){}\[\]]+'''))
      .map((token) => token.trim())
      .where((token) => token.isNotEmpty)
      .toList(growable: false);
}

/// `X` 的 basename —— 注意 `escape` 里的引号内容不是命令，但它已经被切开了。
String _basename(String token) {
  final slash = token.lastIndexOf('/');
  return slash < 0 ? token : token.substring(slash + 1);
}

/// 一次中转调用：跑 `adb shell <command>`，回传退出码与两路输出。
///
/// 命令本身由手机侧生成（多语句脚本），所以这里不拼 `; echo rc=$?`，直接拿 adb 的退出码。
class RelayShellRunner {
  const RelayShellRunner(this.adb);

  final DesktopAdb adb;

  Future<Map<String, Object?>> run(
    DesktopDevice device,
    String command, {
    // 比手机侧的读超时（120 秒）再宽一点，避免电脑先杀掉还在等的 adb 进程。
    Duration timeout = const Duration(seconds: 150),
  }) async {
    final rejection = readonlyShellRejection(command);
    if (rejection != null) {
      throw FormatException(rejection);
    }
    final Process process;
    try {
      process = await adb.startProcess(adb.executable, [
        if (device.transportId case final transport?) ...[
          '-t',
          '$transport',
        ] else ...[
          '-s',
          device.serial,
        ],
        'shell',
        command,
      ]);
    } on ProcessException catch (error) {
      throw StateError('ADB 无法启动：$error');
    }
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
          throw TimeoutException('命令超时（${timeout.inSeconds} 秒）。');
        },
      );
      return {
        'code': code,
        'stdout': await out,
        'stderr': await err,
      };
    } finally {
      process.kill();
    }
  }
}
