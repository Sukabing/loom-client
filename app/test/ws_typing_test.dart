import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/core/config.dart';
import 'package:loom/data/ws.dart';

/// 真的连一条本地 WebSocket，把 1005 的帧格式钉死。
///
/// 单测能证明"状态机想发什么"，但不能证明"发出去的字节长什么样" ——
/// 命令字写错、字段名写成 camelCase、ttl 忘了带，单测全绿而服务端一条也读不懂。
/// 所以这里起一台回环服务器，直接读客户端写出来的 JSON。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late StreamController<Map<String, dynamic>> frames;
  late WsClient client;

  setUp(() async {
    frames = StreamController<Map<String, dynamic>>.broadcast();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen(
        (raw) {
          try {
            frames.add(jsonDecode(raw as String) as Map<String, dynamic>);
          } catch (_) {
            // 脏帧不影响这一组断言
          }
        },
        onError: (_) {},
        cancelOnError: false,
      );
    });

    SharedPreferences.setMockInitialValues({
      'server_host': 'http://127.0.0.1:${server.port}',
    });
    await Config.load();

    client = WsClient(token: 'tok', deviceId: 'dev');
  });

  tearDown(() async {
    client.dispose();
    await frames.close();
    await server.close(force: true);
  });

  /// 等到收到 [count] 帧（或超时）。
  Future<List<Map<String, dynamic>>> waitFrames(int count) async {
    final received = <Map<String, dynamic>>[];
    final done = Completer<void>();
    late final StreamSubscription<Map<String, dynamic>> sub;
    sub = frames.stream.listen((frame) {
      received.add(frame);
      if (received.length >= count && !done.isCompleted) done.complete();
    });
    try {
      await done.future.timeout(const Duration(seconds: 3));
    } finally {
      await sub.cancel();
    }
    return received;
  }

  test('连接未就绪时 sendTyping 返回 false，不抛异常也不排队', () {
    expect(client.state, WsState.idle);
    expect(client.sendTyping('c2c_1_3', true), isFalse);
    expect(client.sendTyping('c2c_1_3', false), isFalse);
  });

  test('sendTyping 按协议发 1005：cmd / cid / typing / ttl_ms', () async {
    await client.connect();
    expect(client.state, WsState.live);

    final waiting = waitFrames(1);
    expect(client.sendTyping('c2c_1_3', true), isTrue);
    final frame = (await waiting).single;

    expect(frame['cmd'], 1005);
    expect(frame['cmd'], Cmd.typing);
    expect(frame['data'], {
      'cid': 'c2c_1_3',
      'typing': true,
      'ttl_ms': 8000,
    });
    // 只发状态：帧里不该出现草稿 / 正文相关的任何字段
    expect((frame['data'] as Map).keys.toSet(), {'cid', 'typing', 'ttl_ms'});
  });

  test('typing=false 与自定义 ttl 也被带上（失焦 / 后台用同一条命令）', () async {
    await client.connect();
    expect(client.state, WsState.live);

    final waiting = waitFrames(2);
    client.sendTyping('c2c_1_3', true);
    client.sendTyping('c2c_1_3', false, ttlMs: 3000);
    final sent = await waiting;

    expect(sent[0]['data'], {'cid': 'c2c_1_3', 'typing': true, 'ttl_ms': 8000});
    expect(sent[1]['data'], {'cid': 'c2c_1_3', 'typing': false, 'ttl_ms': 3000});
    // 两条帧都带 seq：服务端回包能对号，客户端不等它（fire-and-forget）
    expect(sent[0]['seq'], isA<int>());
    expect(sent[1]['seq'], isA<int>());
  });
}
