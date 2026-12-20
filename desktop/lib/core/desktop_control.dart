import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

typedef DesktopControlAction =
    FutureOr<Object?> Function(String action, Map<String, dynamic> arguments);

class DesktopControlServer {
  DesktopControlServer._(this._server, this._manifest, this._token, this._run);

  static const manifestName = 'DesktopControl.json';
  // 桌面中转的 shell 命令可能是几十 KB 的批量列举脚本，所以放宽到 128 KB。
  static const _bodyLimit = 128 * 1024;
  final HttpServer _server;
  final File _manifest;
  final String _token;
  final DesktopControlAction _run;

  /// 控制桥端口（桌面中转要把手机上的回环端口转发到这里）。
  int get port => _server.port;

  /// 控制桥令牌（手机侧按 Bearer 携带；只在 USB/ADB 通道上传输）。
  String get token => _token;

  static Future<DesktopControlServer> start({
    required String settingsDirectory,
    required DesktopControlAction run,
  }) async {
    final directory = await Directory(
      settingsDirectory,
    ).create(recursive: true);
    final manifest = File(
      '${directory.path}${Platform.pathSeparator}$manifestName',
    );
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(32, (_) => random.nextInt(256)),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final control = DesktopControlServer._(server, manifest, token, run);
    try {
      server.idleTimeout = const Duration(seconds: 5);
      server.listen((request) {
        unawaited(control._serve(request).catchError((Object _) {}));
      });
      await control._withManifestLock(() async {
        final temporary = File('${manifest.path}.$pid.tmp');
        try {
          await temporary.writeAsString(
            jsonEncode({
              'version': 1,
              'pid': pid,
              'port': server.port,
              'token': token,
            }),
            flush: true,
          );
          await temporary.rename(manifest.path);
        } finally {
          if (await temporary.exists()) await temporary.delete();
        }
      });
      return control;
    } catch (_) {
      await server.close(force: true);
      rethrow;
    }
  }

  Future<void> _withManifestLock(Future<void> Function() action) async {
    final lock = await File(
      '${_manifest.path}.lock',
    ).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      await action();
    } finally {
      await lock.close();
    }
  }

  Future<void> close() async {
    await _server.close(force: true);
    await _withManifestLock(() async {
      if (!await _manifest.exists()) return;
      final Object? data;
      try {
        data = jsonDecode(await _manifest.readAsString());
      } on FormatException {
        return;
      }
      if (data is Map && data['token'] == _token) await _manifest.delete();
    });
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    Map<String, Object?> fail(int status, String error) {
      response.statusCode = status;
      return {'ok': false, 'error': error};
    }

    Map<String, Object?> result;
    if (request.method != 'POST' || request.uri.path != '/control') {
      result = fail(HttpStatus.notFound, 'Unknown control endpoint.');
    } else if (request.headers[HttpHeaders.authorizationHeader]?.singleOrNull !=
        'Bearer $_token') {
      result = fail(HttpStatus.unauthorized, 'Invalid desktop control token.');
    } else if (request.contentLength > _bodyLimit) {
      response.persistentConnection = false;
      result = fail(
        HttpStatus.requestEntityTooLarge,
        'Desktop control request is too large.',
      );
    } else {
      try {
        final bytes = await _readBody(request);
        if (bytes == null) {
          throw const FormatException('Desktop control request is too large.');
        }
        final body = jsonDecode(utf8.decode(bytes));
        if (body is! Map<String, dynamic> || body['action'] is! String) {
          throw const FormatException('A control action is required.');
        }
        result = {
          'ok': true,
          'result': await _run(body['action'] as String, body),
        };
      } on FormatException catch (error) {
        result = fail(HttpStatus.badRequest, error.message);
      } on StateError catch (error) {
        result = fail(HttpStatus.conflict, error.message);
      } on TimeoutException {
        result = fail(
          HttpStatus.requestTimeout,
          'Desktop control request timed out.',
        );
      } catch (_) {
        result = fail(
          HttpStatus.internalServerError,
          'Desktop control action failed.',
        );
      }
    }
    response.add(utf8.encode(jsonEncode(result)));
    await response.close();
  }

  Future<List<int>?> _readBody(HttpRequest request) => request
      .fold<List<int>?>(<int>[], (body, chunk) {
        if (body == null || body.length + chunk.length > _bodyLimit) {
          return null;
        }
        return body..addAll(chunk);
      })
      .timeout(const Duration(seconds: 4));
}
