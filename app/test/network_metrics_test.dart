import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/api.dart';
import 'package:loom/data/network_metrics.dart';
import 'package:loom/data/ws.dart';

/// 网络栏的纯逻辑：WS 状态映射、RTT 计时与格式化、失败保留旧值、
/// 相对时间。全部不依赖 Timer / Widget / 真网络。
///
/// 重点不是"好看时怎么显示"，而是**什么都没测到时不要编数字**：
/// 首次失败必须是「未知」，失败过的旧值必须挂「已过期」。
void main() {
  final clock = DateTime(2026, 11, 20, 12, 0, 0);

  group('WS 状态映射', () {
    test('live 是已连接，connecting/reconnecting 都是连接中', () {
      // 重连中的退避会自己回来，显示「已断开」会让人以为要手动重登。
      expect(deviceLinkStateOf(WsState.live), DeviceLinkState.connected);
      expect(deviceLinkStateOf(WsState.connecting), DeviceLinkState.connecting);
      expect(deviceLinkStateOf(WsState.reconnecting), DeviceLinkState.connecting);
    });

    test('idle 与 offline 都算已断开', () {
      expect(deviceLinkStateOf(WsState.idle), DeviceLinkState.disconnected);
      expect(deviceLinkStateOf(WsState.offline), DeviceLinkState.disconnected);
    });

    test('文案就是三个词，别各页自己发挥', () {
      expect(deviceLinkLabel(DeviceLinkState.connected), '已连接');
      expect(deviceLinkLabel(DeviceLinkState.connecting), '连接中');
      expect(deviceLinkLabel(DeviceLinkState.disconnected), '已断开');
    });
  });

  group('RTT 格式化', () {
    test('毫秒级：不显示假精度', () {
      expect(formatRtt(const Duration(milliseconds: 12)), '12 ms');
      expect(formatRtt(const Duration(milliseconds: 999)), '999 ms');
      // 23.4ms 的抖动比那 0.4 大得多，四舍五入就好
      expect(formatRtt(const Duration(microseconds: 23400)), '23 ms');
    });

    test('亚毫秒：说「<1 ms」，不说 0 ms', () {
      expect(formatRtt(const Duration(microseconds: 800)), '<1 ms');
      expect(formatRtt(Duration.zero), '<1 ms');
    });

    test('秒级切单位：1.2 s / 12 s', () {
      expect(formatRtt(const Duration(milliseconds: 1234)), '1.2 s');
      expect(formatRtt(const Duration(seconds: 12)), '12 s');
    });

    test('null 原样返回（调用方显示「未知」）', () {
      expect(formatRtt(null), isNull);
      expect(formatRtt(const Duration(microseconds: -1)), isNull);
    });
  });

  group('相对时间', () {
    test('从未连上：尚无记录', () {
      expect(formatRelativeTime(null, clock), kNeverConnected);
      expect(kNeverConnected, '尚无记录');
    });

    test('一分钟内是「刚刚」', () {
      expect(formatRelativeTime(clock, clock), '刚刚');
      expect(formatRelativeTime(clock.subtract(const Duration(seconds: 59)), clock), '刚刚');
    });

    test('分钟 / 小时 / 天', () {
      expect(formatRelativeTime(clock.subtract(const Duration(minutes: 3)), clock), '3 分钟前');
      expect(formatRelativeTime(clock.subtract(const Duration(hours: 2)), clock), '2 小时前');
      expect(formatRelativeTime(clock.subtract(const Duration(days: 3)), clock), '3 天前');
    });

    test('时钟被往回拨不显示负数', () {
      expect(formatRelativeTime(clock.add(const Duration(minutes: 5)), clock), '刚刚');
    });
  });

  group('RTT 状态机', () {
    test('启动时是未知，且不算失败过', () {
      const state = RttState.unknown();
      expect(state.unknown, isTrue);
      expect(state.fresh, isFalse);
      expect(state.stale, isFalse);
      expect(state.attempts, 0);
      expect(state.text, isNull);
      expect(state.measuredAt, isNull);
    });

    test('成功后是新鲜值', () {
      final state = const RttState.unknown().success(const Duration(milliseconds: 23), clock);
      expect(state.unknown, isFalse);
      expect(state.fresh, isTrue);
      expect(state.stale, isFalse);
      expect(state.attempts, 1);
      expect(state.measuredAt, clock);
      expect(state.text, '23 ms');
    });

    test('失败保留上一次的数字，只加过期标记', () {
      final measured =
          const RttState.unknown().success(const Duration(milliseconds: 23), clock);
      final failed = measured.failure();
      expect(failed.latency, const Duration(milliseconds: 23));
      expect(failed.measuredAt, clock, reason: '上次成功的时刻不能跟着丢');
      expect(failed.stale, isTrue);
      expect(failed.unknown, isFalse);
      expect(failed.fresh, isFalse);
      expect(failed.attempts, 2);
      expect(failed.text, '23 ms');
    });

    test('首次失败保持未知，不会凭空造一个 0 ms', () {
      final failed = const RttState.unknown().failure();
      expect(failed.unknown, isTrue);
      expect(failed.stale, isFalse, reason: '没有旧值可以过期');
      expect(failed.attempts, 1);
      expect(failed.text, isNull);
    });

    test('过期后再成功：换新数字并清掉过期标记', () {
      final stale = const RttState.unknown()
          .success(const Duration(milliseconds: 200), clock)
          .failure()
          .success(const Duration(milliseconds: 18), clock.add(const Duration(minutes: 1)));
      expect(stale.latency, const Duration(milliseconds: 18));
      expect(stale.stale, isFalse);
      expect(stale.fresh, isTrue);
      expect(stale.attempts, 3);
      expect(stale.measuredAt, clock.add(const Duration(minutes: 1)));
    });
  });

  group('一次往返测量', () {
    test('成功：用停表差值 + 记录时刻', () async {
      final state = await measureRttOnce(
        previous: const RttState.unknown(),
        probe: () async => ApiResult.success({'version': '0.9.0'}),
        now: () => clock,
        stopwatch: () => _StubStopwatch(const Duration(milliseconds: 42)),
      );
      expect(state.latency, const Duration(milliseconds: 42));
      expect(state.measuredAt, clock);
      expect(state.fresh, isTrue);
      expect(state.attempts, 1);
    });

    test('探测返回失败：不更新数字，保留旧值并过期', () async {
      final previous =
          const RttState.unknown().success(const Duration(milliseconds: 7), clock);
      final state = await measureRttOnce(
        previous: previous,
        probe: () async => ApiResult.failure('状态暂不可用', 503, ApiErrorKind.business),
        now: () => clock.add(const Duration(seconds: 30)),
        stopwatch: () => _StubStopwatch(const Duration(milliseconds: 5000)),
      );
      expect(state.latency, const Duration(milliseconds: 7), reason: '失败不能把好数字顶掉');
      expect(state.stale, isTrue);
      expect(state.measuredAt, clock);
    });

    test('探测抛异常：按失败处理，不能把异常漏给页面', () async {
      final state = await measureRttOnce(
        previous: const RttState.unknown(),
        probe: () async => throw StateError('boom'),
        now: () => clock,
        stopwatch: () => _StubStopwatch(const Duration(milliseconds: 5000)),
      );
      expect(state.unknown, isTrue);
      expect(state.stale, isFalse);
      expect(state.attempts, 1);
    });

    test('连续多次：数字跟着最后一次成功走', () async {
      var previous = const RttState.unknown();
      for (final ms in [40, 55, 30]) {
        previous = await measureRttOnce(
          previous: previous,
          probe: () async => ApiResult.success(const <String, dynamic>{}),
          now: () => clock,
          stopwatch: () => _StubStopwatch(Duration(milliseconds: ms)),
        );
      }
      expect(previous.latency, const Duration(milliseconds: 30));
      expect(previous.attempts, 3);
    });
  });
}

/// 固定差值的假停表。只覆盖被测代码真正读的 [elapsed]。
class _StubStopwatch extends Stopwatch {
  _StubStopwatch(this._elapsed);

  final Duration _elapsed;

  @override
  Duration get elapsed => _elapsed;
}
