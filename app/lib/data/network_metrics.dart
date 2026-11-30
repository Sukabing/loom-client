/// 服务器状态页「网络栏」的纯逻辑。
///
/// 这里只做三件事，全部不碰 Timer / Widget，方便单测：
///   1. 把 [WsState] 翻成界面用语（已连接 / 连接中 / 已断开）
///   2. 记住"最近一次连通成功"的时刻，并算相对时间
///   3. 用一次轻量已鉴权请求测 RTT，失败时**保留上一次的数字**并标过期
///
/// 一条必须守住的边界：这里说的"连接状态"是**这台设备**的长连接，
/// 和服务端 `/api/server/status` 里的 `websocket_connections`（所有设备的
/// 连接总数）是两回事。本机断开时服务端照样可能报 3 条连接，反之亦反。
/// 两者的文案因此分开：本机叫「WebSocket 状态」，服务端叫「WebSocket 连接数」。
library;

import 'api.dart';
import 'ws.dart';

/// 本机长连接在界面上的三态。多一档都嫌多：用户只需要知道能不能收到消息。
enum DeviceLinkState {
  /// 长连接已经建好，推送能收到
  connected,

  /// 首次连接或断线重连中
  connecting,

  /// 没连上（未登录 / 已断开 / 等待重连计时）
  disconnected,
}

String deviceLinkLabel(DeviceLinkState state) => switch (state) {
      DeviceLinkState.connected => '已连接',
      DeviceLinkState.connecting => '连接中',
      DeviceLinkState.disconnected => '已断开',
    };

/// [WsState] → 界面三态。
///
/// `reconnecting` 算「连接中」而不是「已断开」：WsClient 的退避重连会自己
/// 回来，显示断开会让用户以为要手动重登。`idle` 是还没开始连，同样不算断。
DeviceLinkState deviceLinkStateOf(WsState state) => switch (state) {
      WsState.live => DeviceLinkState.connected,
      WsState.connecting || WsState.reconnecting => DeviceLinkState.connecting,
      WsState.idle || WsState.offline => DeviceLinkState.disconnected,
    };

/// 从未连上过时的占位文案。集中一处，别在界面上换说法。
const String kNeverConnected = '尚无记录';

/// RTT 从没测通时的占位（首次测量就失败）。
const String kRttUnknown = '未知';

/// 最近一次测量失败、数字是上一次的。
const String kRttStale = '已过期';

/// RTT 的一次测量结果，连同"上一次成功值"的记忆。
///
/// 三种状态在界面上必须分得开：
///   · [unknown] —— 一次都没测通（首次就失败），显示「未知」
///   · [fresh]   —— 最近一次成功，显示数字
///   · [stale]   —— 最近一次失败但以前成功过，显示旧数字 +「已过期」
///
/// 不可变：每次测量返回新实例，页面拿到的是快照，不会半路被改。
class RttState {
  const RttState({
    this.latency,
    this.measuredAt,
    this.stale = false,
    this.attempts = 0,
  });

  /// 启动时的状态：没测过，也不算失败过。
  const RttState.unknown() : this();

  /// 最近一次**成功**测量的耗时。失败不会把它清成 null —— 一个旧的数字
  /// 配上「已过期」比「未知」有用得多。
  final Duration? latency;

  /// 最近一次成功测量的时刻（本地时间）。
  final DateTime? measuredAt;

  /// 最近一次测量失败，[latency] 是上一次的。
  final bool stale;

  /// 一共测了几次。用来区分"还没测过"和"首次就失败"。
  final int attempts;

  bool get unknown => latency == null;

  bool get fresh => latency != null && !stale;

  /// 一次成功测量。
  RttState success(Duration value, DateTime at) => RttState(
        latency: value,
        measuredAt: at,
        attempts: attempts + 1,
      );

  /// 一次失败测量。
  ///
  /// 保留旧值并置 [stale]；以前没成功过就保持「未知」——
  /// 绝不凭空造一个 0 ms 出来，那会被当成"服务器很快"。
  RttState failure() => RttState(
        latency: latency,
        measuredAt: measuredAt,
        stale: latency != null,
        attempts: attempts + 1,
      );

  /// 界面上的数字文案（null = 调用方显示 [kRttUnknown]）。
  String? get text => formatRtt(latency);
}

/// 测一次往返耗时。
///
/// [probe] 应当是一条**轻量、已鉴权**的请求（现在用 `GET /api/version`）：
/// 它走的是和业务请求同一条 Dio 通道（同样的 DNS / TLS / 鉴权头 / 拦截器），
/// 所以量出来的就是用户实际感受到的那段延迟。
///
/// 计时用 [Stopwatch]（单调时钟）：挂钟可能被 NTP 或用户改时间拨动，
/// 用 `DateTime` 相减会量出负数和几小时的"延迟"。
///
/// 失败（异常 / 非 2xx）一律走 [RttState.failure]，不更新数字。
Future<RttState> measureRttOnce({
  required RttState previous,
  required Future<ApiResult> Function() probe,
  required DateTime Function() now,
  Stopwatch Function() stopwatch = Stopwatch.new,
}) async {
  final watch = stopwatch();
  watch.start();
  ApiResult result;
  try {
    result = await probe();
  } catch (_) {
    result = ApiResult.failure('往返测量失败', null, ApiErrorKind.network);
  }
  watch.stop();
  final measuredAt = now();
  return result.ok ? previous.success(watch.elapsed, measuredAt) : previous.failure();
}

/// `800µs` → `<1 ms`、`12 ms`、`1.2 s`。null 原样返回（调用方显示「未知」）。
///
/// 不显示小数毫秒：RTT 的抖动本来就有几十毫秒，`23.4 ms` 是假精度。
String? formatRtt(Duration? latency) {
  if (latency == null) return null;
  final micros = latency.inMicroseconds;
  if (micros < 0) return null;
  if (micros < Duration.microsecondsPerMillisecond) return '<1 ms';
  final ms = (micros / Duration.microsecondsPerMillisecond).round();
  if (ms < 1000) return '$ms ms';
  final seconds = micros / Duration.microsecondsPerSecond;
  return '${seconds.toStringAsFixed(seconds >= 10 ? 0 : 1)} s';
}

/// 相对时间：`刚刚 / 3 分钟前 / 2 小时前 / 3 天前`。
///
/// [time] 为 null（从未连上）时返回 [kNeverConnected]。
/// 时钟被往回拨（time 在未来）时按「刚刚」处理，不显示负数。
String formatRelativeTime(DateTime? time, DateTime now) {
  if (time == null) return kNeverConnected;
  var diff = now.difference(time);
  if (diff.isNegative) diff = Duration.zero;
  if (diff.inSeconds < 60) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  return '${diff.inDays} 天前';
}
