import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/api.dart';
import '../data/network_metrics.dart';
import '../data/ws.dart';

/// 状态页「网络栏」的状态持有者：本机长连接 + 最近连通时间 + RTT。
///
/// 和 ServerStatusController 分开的理由：
///   · 数据来源完全不同 —— 这边是 WsClient 的状态流和一次探测请求，
///     对方是 `/api/server/status` 的开销采样
///   · 失败语义不同 —— 状态请求失败是"整页降级"，RTT 失败只是"这格过期"
///   · 这一栏在本机断开、状态接口也拿不到时仍然有意义（能告诉用户为什么）
///
/// 这里不做定时器：刷新节奏由页面掌握（前台 30 秒 / 回前台立刻），
/// 这样纯逻辑可测，也不会出现"页面关了还在测"。
class NetworkStatusController extends ChangeNotifier {
  NetworkStatusController({
    Stream<WsState>? wsStates,
    WsState initialWsState = WsState.idle,
    DateTime? initialLastConnectedAt,
    Future<ApiResult> Function()? probe,
    DateTime Function()? now,
    Stopwatch Function()? stopwatch,
  })  : _probe = probe,
        _now = now ?? DateTime.now,
        _stopwatch = stopwatch ?? Stopwatch.new,
        _link = deviceLinkStateOf(initialWsState),
        _lastConnectedAt = initialLastConnectedAt {
    if (wsStates != null) _sub = wsStates.listen(_onWsState);
  }

  /// 轻量已鉴权请求（生产用 `GET /api/version`）。null = 这一版没法测。
  final Future<ApiResult> Function()? _probe;
  final DateTime Function() _now;

  /// 计时器工厂。生产用真 [Stopwatch]；测试注入固定差值的假表。
  final Stopwatch Function() _stopwatch;

  StreamSubscription<WsState>? _sub;
  DeviceLinkState _link;
  DateTime? _lastConnectedAt;
  RttState _rtt = const RttState.unknown();
  bool _measuring = false;
  bool _disposed = false;

  /// 本机长连接的界面三态。
  DeviceLinkState get link => _link;

  /// 本机长连接**最近一次建立成功**的时刻；null = 本次会话从未连上。
  ///
  /// 注意这是设备自己的记录，和服务端上报的 `websocket_connections` 无关。
  DateTime? get lastConnectedAt => _lastConnectedAt;

  /// 最近一次 RTT 测量结果（含"上次成功值 + 过期标记"的记忆）。
  RttState get rtt => _rtt;

  /// 正在测往返耗时。
  bool get measuring => _measuring;

  /// 这一版是否具备测量能力。
  bool get canMeasure => _probe != null;

  String get linkLabel => deviceLinkLabel(_link);

  /// 「最近连通」的相对时间文案（从未连上 → 「尚无记录」）。
  String get lastConnectedLabel => formatRelativeTime(_lastConnectedAt, _now());

  void _onWsState(WsState state) {
    if (_disposed) return;
    final next = deviceLinkStateOf(state);
    var changed = next != _link;
    _link = next;
    // 每次 live 都算一次"建立成功"：断线重连成功时 WsClient 会再发一次 live，
    // 相对时间因此自己往前跳，不需要页面额外订阅 reconnects。
    if (state == WsState.live) {
      _lastConnectedAt = _now();
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// 测一次 RTT。
  ///
  /// 并发调用会被忽略（30 秒定时器和手动刷新可能撞上）：两次并发探测
  /// 只会让数字更难看，不会更准。
  Future<void> measureRtt() async {
    if (_disposed) return;
    final probe = _probe;
    if (probe == null) {
      // 没有探测通道：仍然通知一次，让「最近连通」的相对时间跟着刷新。
      notifyListeners();
      return;
    }
    if (_measuring) return;
    _measuring = true;
    notifyListeners();
    try {
      final next = await measureRttOnce(
        previous: _rtt,
        probe: probe,
        now: _now,
        stopwatch: _stopwatch,
      );
      if (_disposed) return;
      _rtt = next;
    } finally {
      if (!_disposed) {
        _measuring = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    // 幂等：页面被快速重建 / 测试里重复收尾时，别让 dispose 变成异常源。
    if (_disposed) return;
    _disposed = true;
    _sub?.cancel();
    _sub = null;
    super.dispose();
  }
}
