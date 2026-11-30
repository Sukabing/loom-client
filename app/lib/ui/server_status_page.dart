import 'dart:async';

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../data/network_metrics.dart';
import '../data/server_status.dart';
import '../state/app_state.dart';
import '../state/network_status_controller.dart';
import '../state/server_status_controller.dart';

/// 设置 → 服务器状态。**只读**。
///
/// 刷新节奏：打开时一次、回前台一次、前台每 30 秒一次，外加手动刷新按钮。
/// 进后台一律停表：用户看不见的时候不该耗电、也不该留下"刷新失败"的记录。
/// 请求失败保留上一份数据并标「采样时间 / 已过期」—— 页面突然清空比数字旧
/// 更吓人。管理员字段（磁盘余量、运维详情）服务端没返回就整组不出现。
///
/// 页面顶部的「本机网络」和下面的「服务端网络」是两套东西，故意分开标：
/// 前者是**这台设备**的长连接与往返耗时，后者是服务端统计的**全部设备**连接数
/// 与在线人数。把两者混成一行，用户会以为自己掉线了服务器就没人了。
class ServerStatusPage extends StatefulWidget {
  const ServerStatusPage({
    super.key,
    this.controller,
    this.networkController,
    this.autoRefresh = true,
  });

  /// 测试注入用。为 null 时页面自己从 [AppState.api] 建一个。
  final ServerStatusController? controller;

  /// 网络栏（本机连接 / 最近连通 / RTT）。同样为测试注入用。
  final NetworkStatusController? networkController;

  /// 组件测试里关掉，免得 Timer 挂到测试结束。
  final bool autoRefresh;

  @override
  State<ServerStatusPage> createState() => _ServerStatusPageState();
}

class _ServerStatusPageState extends State<ServerStatusPage> with WidgetsBindingObserver {
  static const Duration _refreshInterval = Duration(seconds: 30);

  ServerStatusController? _owned;
  NetworkStatusController? _ownedNetwork;
  Timer? _timer;

  ServerStatusController get _controller => widget.controller ?? _owned!;
  NetworkStatusController get _network => widget.networkController ?? _ownedNetwork!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 两个控制器都注入了就不碰 Provider —— 组件测试不用套 AppState。
    if (widget.controller == null || widget.networkController == null) {
      final app = context.read<AppState>();
      if (widget.controller == null) {
        _owned = ServerStatusController(
          fetchStatus: app.api.serverStatus,
          fetchNotices: app.api.serverNotices,
        );
      }
      if (widget.networkController == null) {
        _ownedNetwork = NetworkStatusController(
          // 直接听长连接的状态流：断线、退避重连、重连成功都会推到这一栏。
          wsStates: app.ws?.states,
          initialWsState: app.wsState,
          // 连接可能早于本页打开就建好了，初始值从 AppState 拿。
          initialLastConnectedAt: app.lastWsConnectedAt,
          // 轻量、已鉴权、和服务端状态接口同一条 Dio 通道 —— 量出来就是
          // 用户下一次发消息要等的那个往返。
          probe: app.api.version,
        );
      }
    }
    _controller.addListener(_onControllerChanged);
    _network.addListener(_onControllerChanged);
    _startTimer();
    // 页面打开就刷新一次。放到首帧之后，别在 build 里触发网络。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshAll());
    });
  }

  @override
  void dispose() {
    _stopTimer();
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_onControllerChanged);
    _network.removeListener(_onControllerChanged);
    _owned?.dispose();
    _ownedNetwork?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startTimer();
      // 回前台立刻测一次：用户刚切回来，看到的应该是现在的延迟。
      unawaited(_refreshAll());
    } else {
      // 后台不刷：省电，也不在用户看不见时制造失败记录。
      _stopTimer();
    }
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  /// 状态快照和 RTT 各走各的：RTT 失败不该把整页状态也拖成失败，
  /// 反过来也一样。所以并发发起、各自维护自己的失败标记。
  Future<void> _refreshAll() async {
    await Future.wait<void>([
      _controller.refresh(),
      _network.measureRtt(),
    ]);
  }

  void _startTimer() {
    if (!widget.autoRefresh) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    _timer?.cancel();
    _timer = Timer.periodic(_refreshInterval, (_) {
      if (mounted) unawaited(_refreshAll());
    });
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    final controller = _controller;
    final network = _network;
    final snapshot = controller.snapshot;

    Widget sectionLabel(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
          child: Text(text, style: style.sm.copyWith(color: colors.mutedForeground)),
        );

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        suffixes: [
          FButton.icon(
            onPress: controller.refreshing || network.measuring
                ? null
                : () => unawaited(_refreshAll()),
            child: const Icon(Icons.refresh_rounded),
          ),
        ],
        title: const Text('服务器状态'),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          if (snapshot == null)
            _EmptyState(controller: controller)
          else
            _StatusBanner(controller: controller, snapshot: snapshot),
          // 本机网络与状态接口是否可用无关：整页拿不到数据时，这一栏
          // 恰恰是用户最需要的（"到底是我断了还是服务器挂了"）。
          _LocalNetworkSection(network: network, sectionLabel: sectionLabel),
          if (snapshot != null) ...[
            for (final group in snapshot.groups) ...[
              sectionLabel(group.title),
              FTileGroup(
                children: [
                  for (final metric in group.metrics)
                    FTile(
                      title: Text(metric.label),
                      subtitle: Text(
                        metric.value ?? kServerStatusMissing,
                        style: style.xs.copyWith(
                          color: metric.provided
                              ? colors.foreground
                              : colors.mutedForeground,
                        ),
                      ),
                    ),
                ],
              ),
            ],
            _NoticesSection(snapshot: snapshot, sectionLabel: sectionLabel),
          ],
          const SizedBox(height: 20),
          Center(
            child: Text(
              '只读页面：普通客户端看不到管理员专属的运维字段。',
              textAlign: TextAlign.center,
              style: style.xs.copyWith(color: colors.mutedForeground),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

/// 「本机网络」：长连接状态 / 最近连通 / 请求往返。
///
/// 故意不合并成一行数字：三者失败的原因完全不同（长连接断了但 HTTP 还通、
/// HTTP 通了但某次探测超时），混在一起就没法排障。
class _LocalNetworkSection extends StatelessWidget {
  const _LocalNetworkSection({required this.network, required this.sectionLabel});

  final NetworkStatusController network;
  final Widget Function(String) sectionLabel;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    final rtt = network.rtt;
    final linkColor = switch (network.link) {
      DeviceLinkState.connected => colors.primary,
      DeviceLinkState.connecting => colors.mutedForeground,
      DeviceLinkState.disconnected => colors.destructive,
    };
    final latencyText = formatRtt(rtt.latency) ?? kRttUnknown;
    final latencyColor = rtt.stale
        ? colors.destructive
        : (rtt.unknown ? colors.mutedForeground : colors.foreground);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sectionLabel('本机网络'),
        FTileGroup(
          children: [
            FTile(
              prefix: Icon(
                switch (network.link) {
                  DeviceLinkState.connected => Icons.wifi_rounded,
                  DeviceLinkState.connecting => Icons.sync_rounded,
                  DeviceLinkState.disconnected => Icons.wifi_off_rounded,
                },
                size: 20,
                color: linkColor,
              ),
              title: const Text('WebSocket 状态'),
              subtitle: Text(
                '这台设备的长连接',
                style: style.xs.copyWith(color: colors.mutedForeground),
              ),
              details: Text(
                network.linkLabel,
                style: style.sm.copyWith(
                  color: linkColor,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            FTile(
              prefix: const Icon(Icons.history_rounded, size: 20),
              title: const Text('最近连通'),
              subtitle: Text(
                '连接建立成功的时刻',
                style: style.xs.copyWith(color: colors.mutedForeground),
              ),
              details: Text(
                network.lastConnectedLabel,
                style: style.sm.copyWith(
                  fontWeight: FontWeight.w600,
                  color: network.lastConnectedAt == null
                      ? colors.mutedForeground
                      : colors.foreground,
                ),
              ),
            ),
            FTile(
              prefix: const Icon(Icons.speed_rounded, size: 20),
              title: const Text('请求往返 (RTT)'),
              subtitle: Text(
                _rttHint(rtt),
                style: style.xs.copyWith(color: colors.mutedForeground),
              ),
              details: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    latencyText,
                    style: style.sm.copyWith(
                      fontWeight: FontWeight.w600,
                      color: latencyColor,
                    ),
                  ),
                  if (rtt.stale) ...[
                    const SizedBox(width: 6),
                    const _Badge(kRttStale),
                  ],
                ],
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6, left: 4),
          child: Text(
            '本机状态只说明这台设备；服务端上报的连接数见下方「服务端网络」，两者不是一回事。',
            style: style.xs.copyWith(color: colors.mutedForeground),
          ),
        ),
      ],
    );
  }
}

/// RTT 那一行的说明文字。把"没测过 / 测不通 / 上次成功"说清楚，
/// 免得用户对着一个数字猜它是不是新鲜的。
String _rttHint(RttState rtt) {
  if (rtt.unknown) {
    return rtt.attempts == 0 ? '每 30 秒测一次' : '尚未测通，稍后重试';
  }
  final at = rtt.measuredAt;
  if (at == null) return rtt.stale ? '测量失败，显示上次结果' : '最近一次测量';
  final time = formatServerTime(at);
  return rtt.stale ? '测量失败，上次成功在 $time' : '上次测量 $time';
}

/// 小标签（已过期 / 过期原因）。banner 和网络栏共用一套样式。
class _Badge extends StatelessWidget {
  const _Badge(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: colors.destructive.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text, style: style.xs.copyWith(color: colors.destructive)),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.controller});

  final ServerStatusController controller;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    if (controller.loading) {
      return Padding(
        padding: const EdgeInsets.only(top: 48),
        child: Column(
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: 12),
            Text('正在读取服务器状态…',
                style: style.sm.copyWith(color: colors.mutedForeground)),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 48),
      child: Column(
        children: [
          Icon(Icons.cloud_off_outlined, color: colors.mutedForeground),
          const SizedBox(height: 10),
          Text(
            controller.error ?? '暂时拿不到服务器状态',
            textAlign: TextAlign.center,
            style: style.sm.copyWith(color: colors.mutedForeground),
          ),
          const SizedBox(height: 8),
          FButton(
            onPress: () => unawaited(controller.refresh()),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({required this.controller, required this.snapshot});

  final ServerStatusController controller;
  final ServerStatusSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    final stale = controller.stale;
    final uptime = formatUptime(snapshot.uptimeSeconds);
    final version = snapshot.version;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: colors.secondary,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  version == null ? '服务器版本未知' : '服务器 v$version',
                  style: style.sm.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (stale)
                const _Badge('已过期'),
            ],
          ),
          if (uptime != null) ...[
            const SizedBox(height: 4),
            Text('已运行 $uptime', style: style.xs.copyWith(color: colors.mutedForeground)),
          ],
          const SizedBox(height: 4),
          Text(
            '采样时间 ${formatServerTime(snapshot.sampledAt)}'
            '${snapshot.sampledAtProvided ? '' : '（客户端收到响应的时刻）'}',
            style: style.xs.copyWith(color: colors.mutedForeground),
          ),
          if (controller.failed) ...[
            const SizedBox(height: 4),
            Text(
              '${controller.error ?? '刷新失败'}，下面保留上次数据',
              style: style.xs.copyWith(color: colors.destructive),
            ),
          ],
          if (controller.refreshing) ...[
            const SizedBox(height: 4),
            Text('刷新中…', style: style.xs.copyWith(color: colors.mutedForeground)),
          ],
        ],
      ),
    );
  }
}

class _NoticesSection extends StatelessWidget {
  const _NoticesSection({required this.snapshot, required this.sectionLabel});

  final ServerStatusSnapshot snapshot;
  final Widget Function(String) sectionLabel;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sectionLabel('存储通知'),
        if (!snapshot.noticesProvided)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              kServerStatusMissing,
              style: style.xs.copyWith(color: colors.mutedForeground),
            ),
          )
        else if (snapshot.notices.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text('还没有通知', style: style.xs.copyWith(color: colors.mutedForeground)),
          )
        else
          FTileGroup(
            children: [
              for (final notice in snapshot.notices)
                FTile(
                  prefix: const Icon(Icons.notifications_none_rounded, size: 20),
                  title: Text(notice.title),
                  subtitle: Text(
                    notice.detail.isEmpty ? '没有更多细节' : notice.detail,
                    style: style.xs.copyWith(color: colors.mutedForeground),
                  ),
                ),
            ],
          ),
        if (snapshot.noticesStale && snapshot.notices.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 4),
            child: Text(
              '通知刷新失败，显示上次结果',
              style: style.xs.copyWith(color: colors.mutedForeground),
            ),
          ),
      ],
    );
  }
}
