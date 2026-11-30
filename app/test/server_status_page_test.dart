import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';

import 'package:loom/data/api.dart';
import 'package:loom/data/network_metrics.dart';
import 'package:loom/data/server_status.dart';
import 'package:loom/data/ws.dart';
import 'package:loom/state/network_status_controller.dart';
import 'package:loom/state/server_status_controller.dart';
import 'package:loom/ui/server_status_page.dart';

/// 状态页组件测试：成功、失败保留旧数据、缺失字段占位，
/// 以及网络栏（本机连接 / 最近连通 / RTT）和"后台不刷新"。
void main() {
  final sampledAt = DateTime(2026, 11, 20, 12, 0, 0);
  final sampledMs = sampledAt.millisecondsSinceEpoch;

  Map<String, dynamic> status() => {
        'ok': true,
        'sampled_at': sampledMs,
        'version': '0.9.0',
        'uptime_seconds': 90061,
        'websocket_connections': 2,
        'online_accounts': 3,
        'message_count': 1234,
        'message_content_bytes': 2048,
        'sqlite_bytes': 4096,
        'attachment_bytes': 1536,
        'attachment_limit_bytes': 2048,
        'rss_bytes': 1048576,
      };

  /// 网络栏控制器。默认不可测量（probe = null），这样老用例的断言不受影响。
  NetworkStatusController buildNetwork({
    Stream<WsState>? states,
    WsState initial = WsState.idle,
    DateTime? lastConnectedAt,
    Future<ApiResult> Function()? probe,
  }) {
    final controller = NetworkStatusController(
      wsStates: states,
      initialWsState: initial,
      initialLastConnectedAt: lastConnectedAt,
      probe: probe,
      now: () => sampledAt,
      // 固定 42ms：真 Stopwatch 每次都不同，断言会变成玄学。
      stopwatch: () => _StubStopwatch(const Duration(milliseconds: 42)),
    );
    addTearDown(controller.dispose);
    return controller;
  }

  Widget wrap(ServerStatusController controller, NetworkStatusController network) => MaterialApp(
        theme: ThemeData(useMaterial3: true),
        builder: (context, child) => FTheme(
          data: FThemes.zinc.light,
          child: child ?? const SizedBox.shrink(),
        ),
        // 注入两个 controller 之后页面不再需要 AppState，也不起 Timer。
        home: ServerStatusPage(
          controller: controller,
          networkController: network,
          autoRefresh: false,
        ),
      );

  /// 首帧之后 refresh 的 Future 才会完成，多泵两帧让它落到界面上。
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// 让所有分组一次都排得下，省掉滚动带来的脆弱断言。
  void useTallView(WidgetTester tester) {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('加载成功：分组、数值、通知都在，缺的 CPU 显示占位', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({
        'ok': true,
        'notices': [
          {
            'id': 1,
            'kind': 'cleanup_planned',
            'bytes': 1536,
            'created_at': sampledMs,
          }
        ],
      }),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(wrap(controller, buildNetwork()));
    await settle(tester);

    expect(find.text('服务器状态'), findsOneWidget);
    expect(find.text('服务器 v0.9.0'), findsOneWidget);
    expect(find.text('文件存储'), findsOneWidget);
    expect(find.text('1.5 KB'), findsOneWidget);
    expect(find.text('1,234'), findsOneWidget);
    expect(find.text('CPU / 内存'), findsOneWidget);
    expect(find.text('进程 CPU'), findsOneWidget);
    expect(find.text('宿主机 CPU'), findsOneWidget);
    expect(find.text('WebSocket 连接数'), findsOneWidget);
    expect(find.text('在线人数'), findsOneWidget);
    expect(find.text('计划清理旧附件'), findsOneWidget);
    expect(find.text(kServerStatusMissing), findsWidgets);
    expect(find.text('已过期'), findsNothing);
  });

  testWidgets('刷新失败：保留上一份数据，标采样时间与已过期', (tester) async {
    useTallView(tester);
    var fail = false;
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => fail
          ? ApiResult.failure('状态暂不可用', 503, ApiErrorKind.business)
          : ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(wrap(controller, buildNetwork()));
    await settle(tester);
    expect(find.text('1.5 KB'), findsOneWidget);
    expect(find.text('已过期'), findsNothing);

    fail = true;
    await tester.tap(find.byIcon(Icons.refresh_rounded));
    // forui 的 FButton 有水波纹 Timer（200ms），点完要让它走完，
    // 否则测试结束时会报 "A Timer is still pending"。
    await tester.pump(const Duration(milliseconds: 250));
    await settle(tester);

    // 数据没被清空，但明确告诉用户这是旧的。
    expect(find.text('1.5 KB'), findsOneWidget);
    expect(find.text('已过期'), findsOneWidget);
    expect(find.textContaining('采样时间'), findsOneWidget);
    expect(find.textContaining('状态暂不可用'), findsOneWidget);
  });

  testWidgets('字段缺失：显示「当前版本未提供」，管理员分组不出现', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success({'ok': true, 'sampled_at': null}),
      fetchNotices: () async => ApiResult.failure('没有这条路由', 404, ApiErrorKind.business),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(wrap(controller, buildNetwork()));
    await settle(tester);

    expect(find.text('服务器版本未知'), findsOneWidget);
    expect(find.text(kServerStatusMissing), findsWidgets);
    expect(find.text('磁盘余量'), findsNothing);
    expect(find.text('存储通知'), findsOneWidget);
    expect(find.text('已过期'), findsNothing, reason: 'sampled_at 缺失用客户端时间，不算过期');
  });

  testWidgets('首次加载失败：给错误和重试，而不是空白页', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.failure('无法连接服务器', null, ApiErrorKind.network),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(wrap(controller, buildNetwork()));
    await settle(tester);

    expect(find.text('无法连接服务器'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('前台每 30 秒自动刷新（不需要手动点）', (tester) async {
    useTallView(tester);
    var calls = 0;
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async {
        calls++;
        return ApiResult.success(status());
      },
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);

    // 这一条用默认 autoRefresh=true：验证定时器确实挂上了。
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      builder: (context, child) => FTheme(
        data: FThemes.zinc.light,
        child: child ?? const SizedBox.shrink(),
      ),
      home: ServerStatusPage(
        controller: controller,
        networkController: buildNetwork(),
      ),
    ));
    await settle(tester);
    final afterOpen = calls;
    expect(afterOpen, 1, reason: '页面打开先刷新一次');

    await tester.pump(const Duration(seconds: 30));
    await settle(tester);
    expect(calls, afterOpen + 1);

    // 卸掉页面，让 Timer.periodic 被 dispose 取消，别留到测试结束。
    await tester.pumpWidget(const SizedBox());
  });

  // ─── 网络栏 ────────────────────────────────────────────

  testWidgets('网络栏：三种连接状态跟着 WsClient，重连成功刷新最近连通', (tester) async {
    useTallView(tester);
    final states = StreamController<WsState>.broadcast();
    addTearDown(states.close);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);
    final net = buildNetwork(states: states.stream, initial: WsState.connecting);

    await tester.pumpWidget(wrap(controller, net));
    await settle(tester);

    expect(find.text('本机网络'), findsOneWidget);
    expect(find.text('WebSocket 状态'), findsOneWidget);
    expect(find.text('连接中'), findsOneWidget);
    expect(find.text(kNeverConnected), findsOneWidget, reason: '还没连上过');

    states.add(WsState.live);
    await settle(tester);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('连接中'), findsNothing);
    expect(find.text(kNeverConnected), findsNothing);
    expect(find.text('刚刚'), findsOneWidget);

    // 断线：状态变「已断开」，但最近连通时间留着。
    states.add(WsState.offline);
    await settle(tester);
    expect(find.text('已断开'), findsOneWidget);
    expect(find.text('已连接'), findsNothing);
    expect(find.text('刚刚'), findsOneWidget, reason: '断开不该清掉上次成功时间');
  });

  testWidgets('网络栏：服务端连接数与本机状态分开标注', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);

    // 本机已断开，服务端照样报 2 条连接（可能是别的设备）。
    await tester.pumpWidget(wrap(
      controller,
      buildNetwork(initial: WsState.offline),
    ));
    await settle(tester);

    expect(find.text('本机网络'), findsOneWidget);
    expect(find.text('服务端网络'), findsOneWidget);
    expect(find.text('已断开'), findsOneWidget);
    expect(find.text('WebSocket 连接数'), findsOneWidget);
    // 两个数字都在，且没有被合并成一行 —— 页面上同时出现「已断开」和「2」。
    expect(find.text('2'), findsOneWidget);
    expect(find.textContaining('两者不是一回事'), findsOneWidget);
  });

  testWidgets('网络栏 RTT：成功显示数字，失败保留旧值并标已过期', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);
    var rttOk = true;
    final net = buildNetwork(
      probe: () async => rttOk
          ? ApiResult.success(const <String, dynamic>{'version': '0.9.0'})
          : ApiResult.failure('超时', null, ApiErrorKind.network),
    );

    await tester.pumpWidget(wrap(controller, net));
    await settle(tester);

    expect(find.text('请求往返 (RTT)'), findsOneWidget);
    expect(find.text('42 ms'), findsOneWidget);
    expect(find.text(kRttStale), findsNothing);
    expect(find.text(kRttUnknown), findsNothing);

    rttOk = false;
    await tester.tap(find.byIcon(Icons.refresh_rounded));
    await tester.pump(const Duration(milliseconds: 250));
    await settle(tester);

    // 数字不退化成「未知」，而是旧值 + 明确的过期标记。
    expect(find.text('42 ms'), findsOneWidget);
    expect(find.text(kRttStale), findsOneWidget);
    expect(find.textContaining('测量失败'), findsOneWidget);
  });

  testWidgets('网络栏 RTT：首次就测不通显示「未知」，不显示过期', (tester) async {
    useTallView(tester);
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);
    final net = buildNetwork(
      probe: () async => ApiResult.failure('无法连接服务器', null, ApiErrorKind.network),
    );

    await tester.pumpWidget(wrap(controller, net));
    await settle(tester);

    expect(find.text(kRttUnknown), findsOneWidget);
    expect(find.text(kRttStale), findsNothing);
    expect(find.textContaining('尚未测通'), findsOneWidget);
  });

  testWidgets('后台停止刷新，回前台立刻测一次 RTT', (tester) async {
    useTallView(tester);
    var statusCalls = 0;
    var rttCalls = 0;
    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async {
        statusCalls++;
        return ApiResult.success(status());
      },
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);
    final net = buildNetwork(probe: () async {
      rttCalls++;
      return ApiResult.success(const <String, dynamic>{'version': '0.9.0'});
    });

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      builder: (context, child) => FTheme(
        data: FThemes.zinc.light,
        child: child ?? const SizedBox.shrink(),
      ),
      home: ServerStatusPage(controller: controller, networkController: net),
    ));
    await settle(tester);
    expect(statusCalls, 1);
    expect(rttCalls, 1, reason: '打开就测一次');

    await tester.pump(const Duration(seconds: 30));
    await settle(tester);
    expect(statusCalls, 2);
    expect(rttCalls, 2, reason: '每 30 秒刷新时测一次');

    // 进后台：定时器必须停掉，而且一次都不许再请求。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(statusCalls, 2, reason: '切后台不额外刷新');
    await tester.pump(const Duration(seconds: 90));
    await settle(tester);
    expect(statusCalls, 2, reason: '后台不再刷新状态');
    expect(rttCalls, 2, reason: '后台不再测往返');

    // 回前台：立刻测一次，并且定时器重新挂上。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(statusCalls, 3, reason: '回前台立刻刷新');
    expect(rttCalls, 3, reason: '回前台立刻测一次 RTT');

    await tester.pump(const Duration(seconds: 30));
    await settle(tester);
    expect(rttCalls, 4, reason: '定时器回来了');

    // 卸页面收尾，别把 Timer 留到测试结束。
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手机宽度：网络栏三行都排得下，不溢出', (tester) async {
    // 上面几条都用超宽视图图省事，这一条专门用 360×740 的真机宽度：
    // 一旦哪天 RTT 那行加上「已过期」标签撑破布局，这里会直接报 overflow。
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = ServerStatusController(
      now: () => sampledAt,
      fetchStatus: () async => ApiResult.success(status()),
      fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(wrap(
      controller,
      buildNetwork(
        initial: WsState.live,
        lastConnectedAt: sampledAt.subtract(const Duration(hours: 1)),
        probe: () async => ApiResult.failure('超时', null, ApiErrorKind.network),
      ),
    ));
    await settle(tester);

    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('1 小时前'), findsOneWidget);
    // 首次失败 → 未知，标签不会和数字抢位置。
    expect(find.text(kRttUnknown), findsOneWidget);
  });
}

/// 固定差值的假停表：真 Stopwatch 每次都不一样，断言会变成玄学。
class _StubStopwatch extends Stopwatch {
  _StubStopwatch(this._elapsed);

  final Duration _elapsed;

  @override
  Duration get elapsed => _elapsed;
}
