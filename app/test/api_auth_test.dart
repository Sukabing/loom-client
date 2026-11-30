import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:loom/core/config.dart';
import 'package:loom/data/api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('账号 ID 检查发送到当前服务器并携带登录凭据', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = Completer<List<String?>>();
    server.listen((req) async {
      seen.complete([
        req.method,
        req.uri.path,
        req.uri.queryParameters['value'],
        req.headers.value(HttpHeaders.authorizationHeader),
        req.headers.value('X-Device-Id'),
      ]);
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"available":true}');
      await req.response.close();
    });

    await Config.save('http://127.0.0.1:${server.port}');
    final api = Api()..setCredentials(token: 'TOKEN', deviceId: 'device-1');
    final result = await api.checkCustomID('loom-test');

    expect(result.ok, isTrue);
    expect(result.data?['available'], isTrue);
    expect(await seen.future, ['GET', '/api/ids/check', 'loom-test', 'Bearer TOKEN', 'device-1']);
  });

  test('custom_id + 密码登录发送 custom_id/password，不带 key', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = Completer<Map<String, dynamic>>();
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      seen.complete(jsonDecode(body) as Map<String, dynamic>);
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"token":"T","uid":1,"alias":"a","device_id":"d","expire_at":1}');
      await req.response.close();
    });

    await Config.save('http://127.0.0.1:${server.port}');
    final api = Api()..setCredentials(token: 'TOKEN', deviceId: 'device-1');
    await api.login(
      customId: 'example_user',
      password: 'secret',
      deviceId: 'device-1',
      deviceFingerprint: 'fp',
      deviceName: 'dev',
      platform: 'linux',
    );

    final body = await seen.future;
    expect(body['custom_id'], 'example_user');
    expect(body['password'], 'secret');
    expect(body.containsKey('key'), isFalse);
  });

  test('下载时显式绑定的 token 不被全局凭据覆盖', () async {
    // flutter_test 默认把 HttpClient 换成固定 400 的假实现，这里要连本机端口。
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = Completer<String?>();
    server.listen((req) async {
      seen.complete(req.headers.value(HttpHeaders.authorizationHeader));
      req.response.statusCode = HttpStatus.ok;
      req.response.add(const [1, 2, 3]);
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    await Config.save('http://127.0.0.1:${server.port}');
    final api = Api()..setCredentials(token: 'GLOBAL', deviceId: 'device-1');

    // 图片缓存在发起加载时捕获 token：排队期间切号，也必须用旧凭据去下载。
    final result = await api.downloadFileWithStatus('f_test', token: 'BOUND');

    expect(await seen.future, 'Bearer BOUND');
    expect(result.status, HttpStatus.ok);
    expect(result.bytes, const [1, 2, 3]);
  });

  test('切服务器、切账号不会改掉已发起请求的目标和凭据', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final oldServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final newServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seenAuth = Completer<String?>();
    var hitNewServer = false;
    oldServer.listen((req) async {
      seenAuth.complete(req.headers.value(HttpHeaders.authorizationHeader));
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"ok":true,"uid":1}');
      await req.response.close();
    });
    newServer.listen((req) async {
      hitNewServer = true;
      req.response.statusCode = HttpStatus.ok;
      await req.response.close();
    });
    addTearDown(() => oldServer.close(force: true));
    addTearDown(() => newServer.close(force: true));

    await Config.save('http://127.0.0.1:${oldServer.port}');
    final api = Api()..setCredentials(token: 'OLD_TOKEN', deviceId: 'device-1');

    // 请求已经创建，但 Dio 还没把它发出去：这时用户切到另一台服务器，
    // 并且清掉了旧账号的凭据。
    final pending = api.me();
    await Config.save('http://127.0.0.1:${newServer.port}');
    api.clear();

    final result = await pending;
    expect(result.statusCode, HttpStatus.ok);
    expect(await seenAuth.future, 'Bearer OLD_TOKEN');
    expect(hitNewServer, isFalse);
  });
}
