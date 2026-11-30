import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/api.dart';
import 'package:loom/data/network_metrics.dart';
import 'package:loom/data/ws.dart';
import 'package:loom/state/network_status_controller.dart';

/// 网络栏控制器：长连接状态跟着 WsClient 走、重连成功后刷新"最近连通"、
/// RTT 的失败保留语义。不涉及任何 Widget 或真定时器。
void main() {
  late StreamController<WsState> states;

  setUp(() => states = StreamController<WsState>.broadcast());
  tearDown(() => states.close());

  NetworkStatusController build({
    DateTime Function()? now,
    Future<ApiResult> Function()? probe,
    WsState initial = WsState.idle,
    DateTime? lastConnectedAt,
  }) {
    final controller = NetworkStatusController(
      wsStates: states.stream,
      initialWsState: initial,
      initialLastConnectedAt: lastConnectedAt,
      probe: probe,
      now: now,
      stopwatch: () => _StubStopwatch(const Duration(milliseconds: 31)),
    );
    addTearDown(controller.dispose);
    return controller;
  }

  test('长连接状态跟流走；重连成功刷新最近连通时间', () async {
    var clock = DateTime(2026, 11, 20, 12, 0, 0);
    final controller = build(now: () => clock);

    expect(controller.link, DeviceLinkState.disconnected);
    expect(controller.lastConnectedAt, isNull);
    expect(controller.lastConnectedLabel, kNeverConnected);

    states.add(WsState.connecting);
    await pumpEventQueue();
    expect(controller.link, DeviceLinkState.connecting);
    expect(controller.lastConnectedAt, isNull, reason: '连接中还没连上，不该记时间');

    states.add(WsState.live);
    await pumpEventQueue();
    expect(controller.link, DeviceLinkState.connected);
    expect(controller.lastConnectedAt, clock);
    expect(controller.lastConnectedLabel, '刚刚');

    // 断线：状态变，但"上次连通"要留着 —— 那正是用户想知道的信息。
    clock = clock.add(const Duration(minutes: 3));
    states.add(WsState.reconnecting);
    await pumpEventQueue();
    expect(controller.link, DeviceLinkState.connecting);
    expect(controller.lastConnectedLabel, '3 分钟前');

    // 重连成功：自动更新到新的时刻，不需要页面额外订阅 reconnects。
    states.add(WsState.live);
    await pumpEventQueue();
    expect(controller.link, DeviceLinkState.connected);
    expect(controller.lastConnectedAt, clock);
  });

  test('页面打开时连接早就建好了：初始状态与时间从外面带进来', () {
    final connectedAt = DateTime(2026, 11, 20, 11, 40, 0);
    final controller = build(
      now: () => DateTime(2026, 11, 20, 12, 0, 0),
      initial: WsState.live,
      lastConnectedAt: connectedAt,
    );
    expect(controller.link, DeviceLinkState.connected);
    expect(controller.linkLabel, '已连接');
    expect(controller.lastConnectedLabel, '20 分钟前');
  });

  test('RTT 成功 → 失败保留旧值 → 再成功换新值', () async {
    final clock = DateTime(2026, 11, 20, 12, 0, 0);
    var probeOk = true;
    final controller = build(
      now: () => clock,
      probe: () async => probeOk
          ? ApiResult.success(const <String, dynamic>{'version': '0.9.0'})
          : ApiResult.failure('超时', null, ApiErrorKind.network),
    );

    expect(controller.canMeasure, isTrue);
    expect(controller.rtt.unknown, isTrue);

    await controller.measureRtt();
    expect(controller.rtt.latency, const Duration(milliseconds: 31));
    expect(controller.rtt.fresh, isTrue);
    expect(controller.measuring, isFalse);

    probeOk = false;
    await controller.measureRtt();
    expect(controller.rtt.latency, const Duration(milliseconds: 31), reason: '旧值要留着');
    expect(controller.rtt.stale, isTrue);

    probeOk = true;
    await controller.measureRtt();
    expect(controller.rtt.stale, isFalse);
    expect(controller.rtt.fresh, isTrue);
    expect(controller.rtt.attempts, 3);
  });

  test('首次就测不通：未知，不是 0 ms', () async {
    final controller = build(
      probe: () async => ApiResult.failure('无法连接服务器', null, ApiErrorKind.network),
    );
    await controller.measureRtt();
    expect(controller.rtt.unknown, isTrue);
    expect(controller.rtt.attempts, 1);
    expect(controller.rtt.stale, isFalse);
  });

  test('并发测量只发一次探测（定时器与手动刷新撞上）', () async {
    var calls = 0;
    final gate = Completer<void>();
    final controller = build(
      probe: () async {
        calls++;
        await gate.future;
        return ApiResult.success(const <String, dynamic>{});
      },
    );

    final first = controller.measureRtt();
    final second = controller.measureRtt();
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
    expect(controller.measuring, isTrue);

    gate.complete();
    await Future.wait([first, second]);
    expect(calls, 1);
    expect(controller.measuring, isFalse);
    expect(controller.rtt.fresh, isTrue);
  });

  test('没有探测通道：只有状态，不产生假数字', () async {
    final controller = build();
    expect(controller.canMeasure, isFalse);
    await controller.measureRtt();
    expect(controller.rtt.unknown, isTrue);
    expect(controller.rtt.attempts, 0);
  });

  test('dispose 之后既不再测量，也不因迟到的状态事件炸掉', () async {
    final controller = build(probe: () async => ApiResult.success(const <String, dynamic>{}));
    controller.dispose();
    await controller.measureRtt();
    expect(controller.rtt.attempts, 0);
  });
}

/// 固定差值的假停表。
class _StubStopwatch extends Stopwatch {
  _StubStopwatch(this._elapsed);

  final Duration _elapsed;

  @override
  Duration get elapsed => _elapsed;
}
