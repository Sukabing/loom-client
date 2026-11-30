import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/core/chat_image_cache.dart';
import 'package:loom/core/config.dart';
import 'package:loom/data/api.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 把「缓存目录初始化」变成一个可以精确暂停的时刻。
///
/// 图片加载真正危险的那一小段是：已经进了 `ChatImageCache.load()`，但 HTTP
/// 请求还没发出去 —— 旧实现里服务器地址和设备 ID 正是在这之后才去读的。
/// 用 sleep 撞这个窗口不确定，所以直接把 path_provider 的方法通道拦住。
class _SupportDirStub {
  _SupportDirStub._(this.root, this._channel);

  final Directory root;
  final MethodChannel _channel;

  /// 第一次有人来要 support 目录（也就是旧加载已经卡住了）。
  final Completer<void> started = Completer<void>();

  final Completer<void> _release = Completer<void>();
  bool _released = false;

  String get path => root.path;

  static Future<_SupportDirStub> install() async {
    final root = Directory.systemTemp.createTempSync('loom_chat_image_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final stub = _SupportDirStub._(root, channel);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (!stub.started.isCompleted) stub.started.complete();
      await stub._release.future;
      return root.path;
    });
    return stub;
  }

  /// 放行所有还在等目录的加载。
  void release() {
    if (_released) return;
    _released = true;
    _release.complete();
  }

  Future<void> dispose() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    release();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }
}

/// 旧版目录名规则：非字母数字一律换成 `_`。只用来证明某对地址确实会撞，
/// 以及新规则把它们分开了 —— 生产代码里已经没有这个算法。
String _legacyHostSegment(String baseUrl) => baseUrl.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_');

/// 不碰网络的替身：按快照里的服务器地址决定返回哪份字节，并记录被要过几次。
/// 目录名碰撞是纯命名问题，走替身才能让「两台会撞的服务器」都不需要真解析。
class _ScriptedApi extends Api {
  _ScriptedApi(this.bodies);

  /// baseUrl → 该服务器上这个 file_id 的字节
  final Map<String, List<int>> bodies;
  final List<String> requested = [];

  int hits(String baseUrl) => requested.where((b) => b == baseUrl).length;

  @override
  Future<({List<int>? bytes, int? status})> downloadFileWithStatus(
    String fileId, {
    String? token,
    ApiBinding? binding,
  }) async {
    final baseUrl = (binding ?? bindRequest()).baseUrl;
    requested.add(baseUrl);
    final body = bodies[baseUrl];
    return (bytes: body, status: body == null ? 404 : 200);
  }
}

typedef _Seen = ({String? auth, String? device});

class _FakeFileServer {
  _FakeFileServer._(this.server, this.seen, this.body);

  final HttpServer server;
  final List<_Seen> seen;
  final List<int> body;

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  static Future<_FakeFileServer> start({required List<int> body}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final instance = _FakeFileServer._(server, <_Seen>[], body);
    server.listen((req) async {
      instance.seen.add((
        auth: req.headers.value(HttpHeaders.authorizationHeader),
        device: req.headers.value('x-device-id'),
      ));
      req.response.statusCode = HttpStatus.ok;
      req.response.add(body);
      await req.response.close();
    });
    return instance;
  }

  Future<void> close() => server.close(force: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('图片加载卡在缓存目录时切服切号，仍打到原服务器、带原凭据、落原账号目录', () async {
    HttpOverrides.global = null; // flutter_test 默认把 HttpClient 换成固定 400 的假实现
    SharedPreferences.setMockInitialValues({});

    final support = await _SupportDirStub.install();
    addTearDown(support.dispose);

    final serverA = await _FakeFileServer.start(body: const [1, 2, 3]);
    final serverB = await _FakeFileServer.start(body: const [9, 9, 9]);
    addTearDown(serverA.close);
    addTearDown(serverB.close);

    await Config.save(serverA.baseUrl);
    // 生产里整个 App 共用同一个 Api 实例，切号就是在这个实例上改凭据。
    final api = Api()..setCredentials(token: 'TOKEN_A', deviceId: 'device-a');

    // 1. 服务器 A + 账号 7 上发起一张没缓存过的图；加载停在缓存目录初始化。
    final pendingA = ChatImageCache.instance.load(
      api,
      'f_switch',
      accountId: 7,
      token: 'TOKEN_A',
    );
    await support.started.future;
    expect(serverA.seen, isEmpty, reason: '这一刻还没到发 HTTP 请求的时候');

    // 2. 切到服务器 B，在同一个实例上换账号换凭据（旧账号的凭据一起灰掉）。
    await Config.save(serverB.baseUrl);
    api.setCredentials(token: 'TOKEN_B', deviceId: 'device-b');

    // 3. 同一个 file_id 在 B 上另起一次加载：去重键带了服务器与账号，
    //    所以它必须是另一个 future，不能搭 A 的顺风车。
    final pendingB = ChatImageCache.instance.load(
      api,
      'f_switch',
      accountId: 9,
      token: 'TOKEN_B',
    );
    expect(identical(pendingA, pendingB), isFalse);

    // 4. 放行：两个加载各自用自己的快照去下载。
    support.release();
    final resultA = await pendingA;
    final resultB = await pendingB;

    expect(serverA.seen, hasLength(1));
    expect(serverA.seen.single.auth, 'Bearer TOKEN_A');
    expect(serverA.seen.single.device, 'device-a');

    expect(serverB.seen, hasLength(1));
    expect(serverB.seen.single.auth, 'Bearer TOKEN_B');
    expect(serverB.seen.single.device, 'device-b');

    // 旧的写入 A 的账号目录，新的写入 B 的账号目录，两边内容互不覆盖。
    final dirA = '${support.path}/chat-images/${ChatImageCache.serverSegment(serverA.baseUrl)}/u7';
    final dirB = '${support.path}/chat-images/${ChatImageCache.serverSegment(serverB.baseUrl)}/u9';
    expect(resultA.file?.path, '$dirA/f_switch.img');
    expect(resultB.file?.path, '$dirB/f_switch.img');
    expect(await resultA.file!.readAsBytes(), const [1, 2, 3]);
    expect(await resultB.file!.readAsBytes(), const [9, 9, 9]);
  });

  test('发起加载时没有 token，切号后也不会捡起新登录的凭据', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});

    final support = await _SupportDirStub.install();
    addTearDown(support.dispose);

    final server = await _FakeFileServer.start(body: const [4, 5, 6]);
    addTearDown(server.close);

    await Config.save(server.baseUrl);
    // 发起时未登录：实例上没有凭据，也没传 token。
    final api = Api();

    final pending = ChatImageCache.instance.load(api, 'f_anon', accountId: 0);
    await support.started.future;

    // 排队期间登录了一个账号：地址不变，凭据刚写上这个实例。
    api.setCredentials(token: 'TOKEN_AFTER', deviceId: 'device-after');

    support.release();
    final result = await pending;

    expect(server.seen, hasLength(1));
    expect(server.seen.single.auth, isNull, reason: '发起时没登录，就不该带凭据');
    expect(server.seen.single.device, isNull);
    expect(result.ok, isTrue);
    expect(
      result.file?.path,
      '${support.path}/chat-images/${ChatImageCache.serverSegment(server.baseUrl)}/anon/f_anon.img',
    );
  });

  test('旧规则会撞名、账号与 file_id 又相同的两台服务器，各自独立落盘', () async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});

    final support = await _SupportDirStub.install();
    support.release(); // 这条用例不需要卡窗口，目录一要到就放行
    addTearDown(support.dispose);

    // 同一协议、同一端口，只有主机里的分隔符不同：旧规则把它们折叠成
    // 一个目录名，新规则必须把它们分开。
    const addrA = 'http://a-b.example.com:18080';
    const addrB = 'http://a.b.example.com:18080';
    expect(_legacyHostSegment(addrA), _legacyHostSegment(addrB));
    expect(
      ChatImageCache.serverSegment(addrA),
      isNot(ChatImageCache.serverSegment(addrB)),
    );

    final api = _ScriptedApi({addrA: const [1, 2, 3], addrB: const [9, 9, 9]});

    // 同一个账号 ID、同一个 file_id，只换服务器。
    await Config.save(addrA);
    final first = await ChatImageCache.instance.load(api, 'f_collide', accountId: 5, token: 'TOKEN_A');
    await Config.save(addrB);
    final second = await ChatImageCache.instance.load(api, 'f_collide', accountId: 5, token: 'TOKEN_B');

    final pathA = '${support.path}/chat-images/${ChatImageCache.serverSegment(addrA)}/u5/f_collide.img';
    final pathB = '${support.path}/chat-images/${ChatImageCache.serverSegment(addrB)}/u5/f_collide.img';
    expect(first.file?.path, pathA);
    expect(second.file?.path, pathB);
    expect(second.file?.path, isNot(first.file?.path));

    // 第二台必须是回源下载，而不是命中第一台留下的文件。
    expect(api.hits(addrA), 1);
    expect(api.hits(addrB), 1);
    expect(await first.file!.readAsBytes(), const [1, 2, 3]);
    expect(await second.file!.readAsBytes(), const [9, 9, 9]);
  });
}
