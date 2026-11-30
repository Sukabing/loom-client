import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../core/config.dart';

/// 命令字，和服务端 ws.go 保持一致
class Cmd {
  static const handshake = 1001;
  static const ping = 1002;
  static const send = 1003;
  static const pull = 1004;
  static const typing = 1005;         // 「正在输入」状态，只发状态不发正文

  static const pushNewMessage = 3001;
  static const pushReadSync = 3002;   // 某端已读，其他端清红点
  static const pushFriendReq = 3003;  // 有人加我
  static const pushEvents = 3004;     // 有离线事件待拉
  static const pushRecall = 3005;     // 消息被撤回
  static const pushMention = 3006;    // 被 @ 了
  static const pushKick = 3008;       // 服务端把这台设备踢下线（被接管 / 强制下线 / 密钥收回）
}

enum WsState { idle, connecting, live, reconnecting, offline }

/// 长连接。
///
/// 三条纪律（抄自 02 文档 SM-02 / SM-14）：
///   1. 握手失败 = 未登录，不重试，直接回登录页
///   2. 断线重连指数退避 + 抖动，避免服务重启时惊群
///   3. 心跳双向：25 秒发一次，90 秒收不到任何东西就重连
///
/// 纪律 3 的"收不到"必须真的落地，否则半开连接（NAT 超时、服务端重启）
/// 只能等 TCP 自己发现，用户会看着"在线"干等好几分钟。
/// 判定依据是**最后收帧时间**，不是 ping 的回包：服务端回 push 也算活着。
///
/// 并发安全靠"连接代次"（generation）：每条连接建立时领一个号，
/// 所有回包 / onDone / onError 先对号，过期连接的收尾一律不碰当前连接。
class WsClient {
  final String token;
  final String deviceId;

  WebSocketChannel? _ch;
  WsState _state = WsState.idle;
  Timer? _heartbeat;
  Timer? _reconnect;
  int _retry = 0;
  int _reqSeq = 0;
  bool _disposed = false;

  /// 当前连接代次。自增即作废上一条连接的所有在途回调。
  int _generation = 0;

  /// 最后收到任何帧的时间（含 pong / push / 响应帧）
  DateTime _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 是否已经成功连上过。用来区分"首次连接"和"断线恢复"。
  bool _sawLive = false;

  /// 心跳间隔：25 秒发一次 ping，和服务端 ws.go 的节奏对齐
  static const Duration heartbeatInterval = Duration(seconds: 25);

  /// 静默阈值：90 秒没有任何帧就判定连接已死，主动关掉重连
  static const Duration idleTimeout = Duration(seconds: 90);

  final _pending = <int, Completer<Map<String, dynamic>>>{};
  final _stateCtrl = StreamController<WsState>.broadcast();
  final _pushCtrl = StreamController<Map<String, dynamic>>.broadcast();
  final _ackCtrl = StreamController<Map<String, dynamic>>.broadcast();
  final _reconnectCtrl = StreamController<int>.broadcast();

  WsClient({required this.token, required this.deviceId});

  Stream<WsState> get states => _stateCtrl.stream;
  Stream<Map<String, dynamic>> get pushes => _pushCtrl.stream;
  Stream<Map<String, dynamic>> get acks => _ackCtrl.stream;

  /// 断线重连**成功**时广播一次（带新的连接代次）。首次连接不广播。
  ///
  /// 客户端不知道自己断线期间错过了哪些推送，所以这里只负责"告诉上层我又活了"，
  /// 由上层调自己的入口补投影：未读（refreshConversations）、
  /// 撤回与增量消息（loadMessages）、离线事件（pullEvents）。
  Stream<int> get reconnects => _reconnectCtrl.stream;

  WsState get state => _state;

  Future<void> connect() async {
    if (_disposed) return;
    if (_state == WsState.live || _state == WsState.connecting) return;

    _setState(WsState.connecting);
    // 新连接领新代次；从这一刻起，上一条连接的 onDone / onError 全部过期
    final gen = ++_generation;
    _lastFrameAt = DateTime.now();
    try {
      final uri = Uri.parse(
        '${Config.wsBase}/ws?token=${Uri.encodeComponent(token)}'
        '&device_id=${Uri.encodeComponent(deviceId)}',
      );
      final ch = WebSocketChannel.connect(uri);
      _ch = ch;
      await ch.ready;

      // 连上的过程里被 dispose 或被别的 connect 顶掉了：这条连接作废，
      // 别设 state、别起定时器，否则会把新连接的状态搅乱。
      if (_disposed || gen != _generation) {
        try {
          ch.sink.close();
        } catch (_) {}
        return;
      }

      final reconnected = _sawLive;
      _sawLive = true;
      _setState(WsState.live);
      _retry = 0;
      _listen(gen);
      _startHeartbeat(gen);

      // 首次连接不广播（登录流程自己会拉一轮）；重连成功才通知上层对账
      if (reconnected && !_reconnectCtrl.isClosed) _reconnectCtrl.add(gen);
    } catch (_) {
      if (gen != _generation) return;
      _scheduleReconnect(gen);
    }
  }

  void _listen(int gen) {
    _ch!.stream.listen(
      (raw) {
        // 过期连接迟到的帧：直接丢，别污染新连接的状态
        if (gen != _generation) return;
        // 任何帧都算"活着"，包括解不出来的脏帧 —— 能收到就说明链路通
        _lastFrameAt = DateTime.now();

        Map<String, dynamic> f;
        try {
          f = jsonDecode(raw as String) as Map<String, dynamic>;
        } catch (_) {
          return;
        }
        final cmd = f['cmd'] as int? ?? 0;

        if (cmd >= 2000 && cmd < 3000) {
          // 响应帧：先给等着的 Completer，再广播 ack
          final seq = f['seq'] as int?;
          if (seq != null && seq > 0) {
            _pending.remove(seq)?.complete(f);
          }
          if (cmd == Cmd.send + 1000) {
            _ackCtrl.add(f);
          }
        } else if (cmd >= 3000 && cmd < 4000) {
          // 所有推送统一走一条流，带上 cmd 让上层分发
          final d = f['data'];
          final payload = d is Map<String, dynamic> ? d : <String, dynamic>{};
          _pushCtrl.add({'cmd': cmd, ...payload});
        }
      },
      onDone: () => _scheduleReconnect(gen),
      onError: (_) => _scheduleReconnect(gen),
      cancelOnError: true,
    );
  }

  /// 心跳。两条职责：
  ///   - 每 25 秒发一次 ping，让中间设备别把连接静默回收
  ///   - 每轮检查"距上次收帧"是否超过 [idleTimeout]，超了就主动断线重连
  void _startHeartbeat(int gen) {
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(heartbeatInterval, (t) {
      if (gen != _generation || _state != WsState.live) {
        t.cancel();
        return;
      }

      // 静默超时：连接已经不在了（半开 / 服务端重启 / 换网），
      // ping 出去也不会有回音，别等 TCP 超时，直接重连。
      final silent = DateTime.now().difference(_lastFrameAt);
      if (silent > idleTimeout) {
        t.cancel();
        _scheduleReconnect(gen);
        return;
      }

      // 直接写帧、不经过 request：ping 不需要等回包（回包自带 seq，
      // 而且 pong 走的是普通帧路径，收到就刷新 _lastFrameAt），
      // 这样既不会攒下 10 秒超时的 Completer，也不会把发送失败吞进 catchError。
      try {
        _ch?.sink.add(jsonEncode({
          'cmd': Cmd.ping,
          'seq': ++_reqSeq,
          'data': const <String, dynamic>{},
        }));
      } catch (_) {
        // 写不进去就说明连接已经坏了，不用等 90 秒静默阈值
        t.cancel();
        _scheduleReconnect(gen);
      }
    });
  }

  /// 发一个请求并等响应。10 秒超时。
  Future<Map<String, dynamic>> request(int cmd, Map<String, dynamic> data) {
    final ch = _ch;
    if (ch == null || _state != WsState.live) {
      return Future.value({'code': 5903, 'message': '连接未就绪'});
    }
    final seq = ++_reqSeq;
    final c = Completer<Map<String, dynamic>>();
    _pending[seq] = c;

    try {
      ch.sink.add(jsonEncode({
        'cmd': cmd,
        'seq': seq,
        'data': data,
      }));
    } catch (_) {
      _pending.remove(seq);
      return Future.value({'code': 5904, 'message': '发送失败'});
    }

    return c.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _pending.remove(seq);
        return {'code': 5903, 'message': '超时'};
      },
    );
  }

  Future<Map<String, dynamic>> sendMessage({
    required String clientMsgId,
    required String cid,
    required String content,
  }) =>
      request(Cmd.send, {
        'client_msg_id': clientMsgId,
        'cid': cid,
        'content': content,
      });

  Future<Map<String, dynamic>> pull(String cid, int afterSeq) =>
      request(Cmd.pull, {'cid': cid, 'after_seq': afterSeq});

  /// 上报「正在输入」。
  ///
  /// 只发状态（`{"cid", "typing", "ttl_ms"}`），**不带草稿、按键内容或正文**。
  /// fire-and-forget：不登记 Completer、不等 ACK —— 服务端回包没有 waiter，
  /// 会被 `_listen` 里 `seq` 查不到的那条分支直接丢掉，不会攒下 10 秒超时的坑。
  ///
  /// 连接不在 live 就返回 false，调用方不该重试：下一次续期自然会再试一次。
  /// 返回是否真的把帧写进了 sink（诊断 / 测试用）。
  bool sendTyping(String cid, bool typing, {int ttlMs = typingTtlMs}) {
    final ch = _ch;
    if (_disposed || ch == null || _state != WsState.live) return false;
    try {
      ch.sink.add(jsonEncode({
        'cmd': Cmd.typing,
        'seq': ++_reqSeq,
        'data': {
          'cid': cid,
          'typing': typing,
          'ttl_ms': ttlMs,
        },
      }));
      return true;
    } catch (_) {
      // 写不进去说明连接已经坏了，交给心跳 / 静默超时去重连，这里不额外折腾
      return false;
    }
  }

  /// 「正在输入」的租约，和服务端约定 8000ms。
  static const int typingTtlMs = 8000;

  Future<void> reconnectIfStale() async {
    if (_state == WsState.live &&
        DateTime.now().difference(_lastFrameAt) > idleTimeout) {
      _scheduleReconnect(_generation);
    }
    await connect();
  }

  /// 连接断开 / 心跳超时 / 发送失败都走这里。
  ///
  /// 第一件事是校验代次并**立刻换号**：后面旧连接再有任何回调都会被挡掉，
  /// 不会出现"旧连接的 onDone 把刚建好的新连接关掉"。
  void _scheduleReconnect(int gen) {
    if (gen != _generation) return; // 过期连接的善后，交给它的继任者
    _generation++; // 作废这条连接的在途回调

    _heartbeat?.cancel();
    _heartbeat = null;
    _reconnect?.cancel();
    _reconnect = null;
    try {
      _ch?.sink.close();
    } catch (_) {}
    _ch = null;

    // 等在半路的请求直接给失败，别让调用方干等 10 秒超时
    _failPending();

    if (_disposed) return;

    _setState(WsState.reconnecting);

    // 指数退避 + 抖动：1s, 2s, 4s … 上限 30s，每次 ±500ms 随机
    final ms = min(30000, 1000 * (1 << _retry)) + Random().nextInt(500);
    if (_retry < 5) _retry++;

    _reconnect = Timer(Duration(milliseconds: ms), connect);
  }

  /// 连接断了，把还在等的 Completer 全部收掉。
  void _failPending() {
    if (_pending.isEmpty) return;
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final c in waiting) {
      if (!c.isCompleted) c.complete({'code': 5901, 'message': '连接已断开'});
    }
  }

  void _setState(WsState s) {
    if (_state == s) return;
    _state = s;
    if (!_stateCtrl.isClosed) _stateCtrl.add(s);
  }

  void dispose() {
    _disposed = true;
    _generation++; // 让所有在途回调失效
    _heartbeat?.cancel();
    _reconnect?.cancel();
    try {
      _ch?.sink.close();
    } catch (_) {}
    _failPending();
    _stateCtrl.close();
    _pushCtrl.close();
    _ackCtrl.close();
    _reconnectCtrl.close();
  }
}
