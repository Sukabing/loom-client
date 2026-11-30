import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/api.dart';
import 'package:loom/data/presence.dart';
import 'package:loom/state/peer_presence_controller.dart';

/// 在线状态的解析与节流。
///
/// 这些判断全都"看不见"（一行小字），但错了会直接骗用户：
/// 把 failed 当成 offline、把缺失当成 online、把每次切前后台都当成一次
/// 查询机会。所以不测 UI 也要先把这里钉死。
void main() {
  final at = DateTime(2026, 11, 20, 12);
  DateTime clock() => at;

  group('在线状态解析', () {
    test('online：state 与 online 一致', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({
          'uid': 3,
          'online': true,
          'state': 'online',
          'last_seen_at': 1700000000000,
        }),
        now: clock,
      );
      expect(snapshot.presence, PeerPresence.online);
      expect(snapshot.isOnline, isTrue);
      expect(snapshot.lastSeenAt, 1700000000000);
      expect(snapshot.supported, isTrue);
      expect(snapshot.fetchedAt, at);
    });

    test('offline：state 与 online 一致，last_seen_at 保留', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({
          'uid': 3,
          'online': false,
          'state': 'offline',
          'last_seen_at': 1700000000123,
        }),
        now: clock,
      );
      expect(snapshot.presence, PeerPresence.offline);
      expect(snapshot.lastSeenAt, 1700000000123);
    });

    test('unknown：服务端明确说不确定', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({'uid': 3, 'online': false, 'state': 'unknown'}),
        now: clock,
      );
      expect(snapshot.presence, PeerPresence.unknown);
    });

    test('只有 online 布尔时按它推导（老服务端少字段）', () {
      expect(
        PeerPresenceSnapshot.fromResult(
          3,
          ApiResult.success({'uid': 3, 'online': true}),
          now: clock,
        ).presence,
        PeerPresence.online,
      );
      expect(
        PeerPresenceSnapshot.fromResult(
          3,
          ApiResult.success({'uid': 3, 'online': false}),
          now: clock,
        ).presence,
        PeerPresence.offline,
      );
    });

    test('字段缺失 / 类型不对 → 状态未知', () {
      for (final payload in <Map<String, dynamic>>[
        {},
        {'uid': 3},
        {'uid': 3, 'online': null, 'state': null},
        {'uid': 3, 'online': 'true', 'state': 1},
      ]) {
        final snapshot =
            PeerPresenceSnapshot.fromResult(3, ApiResult.success(payload), now: clock);
        expect(snapshot.presence, PeerPresence.unknown, reason: '$payload');
      }
    });

    test('state 与 online 自相矛盾 → 状态未知（不猜）', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({'uid': 3, 'online': true, 'state': 'offline'}),
        now: clock,
      );
      expect(snapshot.presence, PeerPresence.unknown);
    });

    test('uid 对不上（串包）→ 状态未知', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({'uid': 9, 'online': true, 'state': 'online'}),
        now: clock,
      );
      expect(snapshot.presence, PeerPresence.unknown);
    });

    test('非 200 / 网络失败 → 状态未知，但不算能力缺失', () {
      for (final result in [
        ApiResult.failure('服务器错误', 500, ApiErrorKind.business),
        ApiResult.failure('无法连接服务器', null, ApiErrorKind.network),
        ApiResult.failure('未登录', 401, ApiErrorKind.unauthorized),
        ApiResult.failure('无权', 403, ApiErrorKind.forbidden),
      ]) {
        final snapshot = PeerPresenceSnapshot.fromResult(3, result, now: clock);
        expect(snapshot.presence, PeerPresence.unknown);
        expect(snapshot.supported, isTrue, reason: '401/403/500 不是"没这个能力"');
      }
    });

    test('404 / 405 → 状态未知且标记能力不支持', () {
      for (final code in [404, 405]) {
        final result = ApiResult.failure('没有这条路由', code, ApiErrorKind.business);
        expect(isPresenceUnsupported(result), isTrue);
        final snapshot = PeerPresenceSnapshot.fromResult(3, result, now: clock);
        expect(snapshot.presence, PeerPresence.unknown);
        expect(snapshot.supported, isFalse);
      }
      expect(
        isPresenceUnsupported(ApiResult.failure('未登录', 401, ApiErrorKind.unauthorized)),
        isFalse,
      );
    });

    test('last_seen_at 秒级时间戳按毫秒归一', () {
      final snapshot = PeerPresenceSnapshot.fromResult(
        3,
        ApiResult.success({'uid': 3, 'state': 'offline', 'last_seen_at': 1700000000}),
        now: clock,
      );
      expect(snapshot.lastSeenAt, 1700000000000);
    });

    test('能力表：没写在线状态不等于不支持，明确写 false 才关掉', () {
      expect(capabilitiesSupportPresence(null), isTrue);
      expect(capabilitiesSupportPresence({'typing': true}), isTrue);
      expect(capabilitiesSupportPresence({'user_online': false}), isFalse);
      expect(capabilitiesSupportPresence({'presence': true}), isTrue);
      expect(
        capabilitiesSupportPresence({
          'capabilities': ['typing', 'user_online'],
        }),
        isTrue,
      );
    });
  });

  group('30 秒节流', () {
    test('首次放行，29 秒内忽略，刚好 30 秒再放行', () {
      var now = at;
      final throttle = PresenceThrottle(now: () => now);

      expect(throttle.take(3), isTrue);
      now = at.add(const Duration(seconds: 29));
      expect(throttle.take(3), isFalse);
      now = at.add(const Duration(seconds: 30));
      expect(throttle.take(3), isTrue, reason: '边界要放行，别让用户感觉卡了一下');
    });

    test('不同 uid 各自计时', () {
      final throttle = PresenceThrottle(now: () => at);
      expect(throttle.take(3), isTrue);
      expect(throttle.take(3), isFalse);
      expect(throttle.take(4), isTrue);
    });

    test('uid <= 0 永远不查', () {
      final throttle = PresenceThrottle(now: () => at);
      expect(throttle.take(0), isFalse);
      expect(throttle.take(-1), isFalse);
    });
  });

  group('PeerPresenceController', () {
    test('查询成功写入快照，30 秒内重复调用不再发请求', () async {
      var now = at;
      var calls = 0;
      final controller = PeerPresenceController(
        now: () => now,
        fetch: (uid) async {
          calls++;
          return ApiResult.success({'uid': uid, 'online': true, 'state': 'online'});
        },
      );

      await controller.refresh(3);
      expect(calls, 1);
      expect(controller.snapshotFor(3)?.presence, PeerPresence.online);

      await controller.refresh(3);
      expect(calls, 1, reason: '打开 / 回前台连着来也只能打一次');

      now = at.add(const Duration(seconds: 31));
      await controller.refresh(3);
      expect(calls, 2);
      controller.dispose();
    });

    test('请求失败 → 状态未知（不沿用上次的"在线"）', () async {
      var online = true;
      final controller = PeerPresenceController(
        now: () => at,
        throttle: PresenceThrottle(now: () => at, minInterval: Duration.zero),
        fetch: (uid) async => online
            ? ApiResult.success({'uid': uid, 'online': true, 'state': 'online'})
            : ApiResult.failure('无法连接服务器', null, ApiErrorKind.network),
      );

      await controller.refresh(3);
      expect(controller.snapshotFor(3)?.presence, PeerPresence.online);

      online = false;
      await controller.refresh(3);
      expect(controller.snapshotFor(3)?.presence, PeerPresence.unknown);
      controller.dispose();
    });

    test('404 记成不支持，之后不再请求', () async {
      var now = at;
      var calls = 0;
      final controller = PeerPresenceController(
        now: () => now,
        fetch: (uid) async {
          calls++;
          return ApiResult.failure('没有这条路由', 404, ApiErrorKind.business);
        },
      );

      await controller.refresh(3);
      expect(controller.isUnsupported(3), isTrue);
      expect(controller.snapshotFor(3)?.presence, PeerPresence.unknown);
      expect(controller.snapshotFor(3)?.supported, isFalse);

      now = at.add(const Duration(minutes: 5));
      await controller.refresh(3);
      expect(calls, 1, reason: '老服务端不会突然长出这条路由，别反复撞');
      controller.dispose();
    });

    test('能力探测明确关掉时不发请求', () async {
      var calls = 0;
      final controller = PeerPresenceController(
        fetch: (uid) async {
          calls++;
          return ApiResult.success({'uid': uid, 'online': true, 'state': 'online'});
        },
        capabilityProbe: () async => false,
      );

      await controller.refresh(3);
      expect(calls, 0);
      expect(controller.snapshotFor(3)?.presence, PeerPresence.unknown);
      controller.dispose();
    });

    test('并发调用只发一个请求', () async {
      var calls = 0;
      final completer = Completer<ApiResult>();
      final controller = PeerPresenceController(
        now: () => at,
        fetch: (uid) {
          calls++;
          return completer.future;
        },
      );

      final first = controller.refresh(3);
      final second = controller.refresh(3);
      completer.complete(
        ApiResult.success({'uid': 3, 'online': true, 'state': 'online'}),
      );
      await Future.wait([first, second]);
      expect(calls, 1);
      controller.dispose();
    });

    test('clear 之后换账号不会看到上一个人的状态', () async {
      final controller = PeerPresenceController(
        fetch: (uid) async =>
            ApiResult.success({'uid': uid, 'online': true, 'state': 'online'}),
      );
      await controller.refresh(3);
      expect(controller.snapshotFor(3), isNotNull);
      controller.clear();
      expect(controller.snapshotFor(3), isNull);
      controller.dispose();
    });
  });
}
