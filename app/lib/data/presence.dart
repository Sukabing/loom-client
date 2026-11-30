/// 私聊在线状态：解析 + 节流。
///
/// 服务端契约（并行开发中）：
///
///   GET /api/users/{uid}/online
///   → {"uid":3,"online":true,"state":"online","last_seen_at":1700000000000}
///   401 未登录 / 403 无权；老服务端没有这条路由 → 404
///
/// 这个文件只做两件容易出错的事：
///   1. 把各种异常响应（失败 / 非 200 / 字段缺失 / 自相矛盾）统一收敛成
///      「状态未知」，别让 UI 自己判断 —— 判断散在界面里，迟早有一处漏掉；
///   2. 把「回到前台再查一次」限制成 30 秒一次，避免切来切去把服务端打穿。
///
/// 纯 Dart，不碰 Flutter / Timer / 网络，时间从注入的 `now` 取，因此可单测。
library;

import 'api.dart';

/// 对端在线状态。`unknown` 不是"离线"，界面上必须分开说。
enum PeerPresence {
  online,
  offline,
  unknown;

  String get label => switch (this) {
        PeerPresence.online => '在线',
        PeerPresence.offline => '离线',
        PeerPresence.unknown => '状态未知',
      };
}

/// 一次查询的结果快照。
///
/// `supported == false` 表示服务端没有这个能力（404/405）。这种情况下
/// 后续不再重试，界面固定显示「状态未知」。
class PeerPresenceSnapshot {
  const PeerPresenceSnapshot({
    required this.uid,
    required this.presence,
    required this.fetchedAt,
    this.lastSeenAt,
    this.supported = true,
  });

  final int uid;
  final PeerPresence presence;
  final DateTime fetchedAt;

  /// 服务端的 `last_seen_at`（毫秒）。只在离线时有意义，可能缺失。
  final int? lastSeenAt;

  final bool supported;

  bool get isOnline => presence == PeerPresence.online;

  static PeerPresenceSnapshot unknown(
    int uid, {
    DateTime? fetchedAt,
    bool supported = true,
  }) =>
      PeerPresenceSnapshot(
        uid: uid,
        presence: PeerPresence.unknown,
        fetchedAt: fetchedAt ?? DateTime.now(),
        supported: supported,
      );

  /// 把一次 HTTP 结果翻译成状态。
  ///
  /// 规则（越靠前的越优先）：
  ///   · 请求失败 / 非 2xx / 没有 body          → unknown
  ///   · uid 与请求的不一致（串包）              → unknown
  ///   · state 与 online 同时存在且互相矛盾      → unknown
  ///   · state 是 online/offline                → 以 state 为准
  ///   · 只有 online 布尔                        → 由它推导
  ///   · 两者都没有 / 类型不对                    → unknown
  factory PeerPresenceSnapshot.fromResult(
    int uid,
    ApiResult result, {
    DateTime Function()? now,
  }) {
    final at = (now ?? DateTime.now)();
    final unsupported = isPresenceUnsupported(result);
    if (!result.ok || result.data == null) {
      return unknown(uid, fetchedAt: at, supported: !unsupported);
    }
    final data = result.data!;

    final remoteUid = data['uid'];
    if (remoteUid is num && remoteUid.toInt() != uid) {
      return unknown(uid, fetchedAt: at);
    }

    final state = data['state'];
    final online = data['online'];
    final hasState = state is String &&
        (state == 'online' || state == 'offline' || state == 'unknown');

    PeerPresence presence;
    if (hasState) {
      final fromState = switch (state) {
        'online' => PeerPresence.online,
        'offline' => PeerPresence.offline,
        _ => PeerPresence.unknown,
      };
      if (online is bool) {
        final fromBool = online ? PeerPresence.online : PeerPresence.offline;
        // 两个字段说的是两件事时不猜，按未知处理。
        presence = fromState == PeerPresence.unknown || fromState != fromBool
            ? PeerPresence.unknown
            : fromState;
      } else {
        presence = fromState;
      }
    } else if (online is bool) {
      presence = online ? PeerPresence.online : PeerPresence.offline;
    } else {
      presence = PeerPresence.unknown;
    }

    return PeerPresenceSnapshot(
      uid: uid,
      presence: presence,
      fetchedAt: at,
      lastSeenAt: _asEpochMs(data['last_seen_at']),
    );
  }

  @override
  String toString() => 'PeerPresenceSnapshot($uid, ${presence.name})';
}

/// 这条路由是不是"服务端不支持"。
///
/// 404：老服务端根本没注册这条路由；405：注册了但不接受 GET。
/// 401/403 是"你这个人不行"，属于请求失败而不是能力缺失，不能永久放弃。
bool isPresenceUnsupported(ApiResult result) {
  if (result.ok) return false;
  return result.statusCode == 404 || result.statusCode == 405;
}

/// `/api/capabilities` 明确写了不支持在线状态时返回 false。
///
/// 注意默认值是 **true**：老服务端的能力表里只有 typing，缺字段不等于不支持，
/// 不能据此把功能关掉 —— 真正的判定交给请求结果（404/405）。
bool capabilitiesSupportPresence(Map<String, dynamic>? capabilities) {
  if (capabilities == null) return true;
  const keys = ['user_online', 'presence', 'online_status'];
  for (final key in keys) {
    final value = capabilities[key];
    if (value is bool) return value;
  }
  final list = capabilities['capabilities'];
  if (list is List) {
    return list.any((item) => item is String && keys.contains(item));
  }
  return true;
}

/// 每个 uid 的查询节流。
///
/// `take()` 是原子的：判断和记录一次完成，调用方不会因为忘记录时间而打穿。
class PresenceThrottle {
  PresenceThrottle({
    this.minInterval = defaultMinInterval,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// 30 秒足够：在线状态不是秒级精确的东西，切前后台也不该每切一次发一次。
  static const Duration defaultMinInterval = Duration(seconds: 30);

  final Duration minInterval;
  final DateTime Function() _now;
  final Map<int, DateTime> _lastQueriedAt = {};

  /// 这个 uid 现在能不能查。返回 true 的同时已记下时间。
  bool take(int uid, {DateTime? at}) {
    if (uid <= 0) return false;
    final moment = at ?? _now();
    final last = _lastQueriedAt[uid];
    // 刚好 30 秒要放行：`<` 而不是 `<=`。
    if (last != null && moment.difference(last) < minInterval) return false;
    _lastQueriedAt[uid] = moment;
    return true;
  }

  void forget(int uid) => _lastQueriedAt.remove(uid);

  void clear() => _lastQueriedAt.clear();
}

int? _asEpochMs(Object? raw) {
  if (raw is num) {
    final value = raw.toInt();
    if (value <= 0) return null;
    // 服务端约定毫秒；万一有人给的是秒，按年份量级兜一下。
    return value < 100000000000 ? value * 1000 : value;
  }
  if (raw is String) return _asEpochMs(int.tryParse(raw));
  return null;
}
