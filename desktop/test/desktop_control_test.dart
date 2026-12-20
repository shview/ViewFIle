import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/desktop_control.dart';

Future<(int, Map<String, dynamic>)> request(
  Map<String, dynamic> manifest,
  String body, {
  String? token,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final outbound = await client.postUrl(
      Uri.http('127.0.0.1:${manifest['port']}', '/control'),
    );
    if (token != null) {
      outbound.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    final bytes = utf8.encode(body);
    outbound.contentLength = bytes.length;
    outbound.add(bytes);
    final inbound = await outbound.close();
    final payload =
        jsonDecode(await utf8.decoder.bind(inbound).join())
            as Map<String, dynamic>;
    return (inbound.statusCode, payload);
  } finally {
    client.close(force: true);
  }
}

void main() {
  test('desktop control requires its token and bounds input', () async {
    final scratch = await Directory.systemTemp.createTemp(
      'viewfile-desktop-mcp-',
    );
    addTearDown(() => scratch.delete(recursive: true));
    final invoked = <String>[];
    final server = await DesktopControlServer.start(
      settingsDirectory: scratch.path,
      run: (action, arguments) {
        invoked.add(action);
        return {'query': arguments['query']};
      },
    );
    final manifestFile = File(
      '${scratch.path}${Platform.pathSeparator}${DesktopControlServer.manifestName}',
    );
    try {
      final manifest =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      final token = manifest['token'] as String;
      expect(manifest['version'], 1);
      expect(manifest['pid'], pid);
      expect(token.length, greaterThanOrEqualTo(32));
      const body = '{"action":"search","query":"测试"}';
      expect((await request(manifest, body)).$1, HttpStatus.unauthorized);
      expect(
        (await request(manifest, '{}', token: token)).$1,
        HttpStatus.badRequest,
      );
      expect(
        // 上限放宽到 128 KB 是为了让桌面中转的批量列举脚本（几十 KB）能过；
        // 超过上限仍然回 413。
        (await request(manifest, 'x' * (128 * 1024 + 1), token: token)).$1,
        HttpStatus.requestEntityTooLarge,
      );
      final answer = await request(manifest, body, token: token);
      expect(answer.$1, HttpStatus.ok);
      expect(answer.$2, {
        'ok': true,
        'result': {'query': '测试'},
      });
      expect(invoked, ['search']);
    } finally {
      await server.close();
    }
    expect(await manifestFile.exists(), isFalse);
  });

  test('older control session cannot remove a newer session manifest', () async {
    final scratch = await Directory.systemTemp.createTemp(
      'viewfile-desktop-mcp-',
    );
    addTearDown(() => scratch.delete(recursive: true));
    Future<DesktopControlServer> start() => DesktopControlServer.start(
      settingsDirectory: scratch.path,
      run: (_, _) => null,
    );
    final first = await start();
    final second = await start();
    final manifest = File(
      '${scratch.path}${Platform.pathSeparator}${DesktopControlServer.manifestName}',
    );
    try {
      final published = await manifest.readAsString();
      await first.close();
      expect(await manifest.readAsString(), published);
    } finally {
      await second.close();
    }
    expect(await manifest.exists(), isFalse);
  });
}
