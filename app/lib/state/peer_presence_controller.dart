import 'package:flutter/foundation.dart';

import '../data/api.dart';
import '../data/presence.dart';

/// 拉取某个人在线状态的方式。默认接 [Api.peerOnline]，测试里换成假实现。
typedef PeerOnlineFetcher = Future<ApiResult> Function(int uid);

/// 探测服务端有没有在线状态能力。返回 false 时不再发请求。
typedef PresenceCapabilityProbe = Future<bool> Function();

/// 私聊在线状态的缓存与查询调度。
///
/// 设计取舍：
///   · 查询失败不保留旧结果 —— 在线状态是"此刻"的事实，拿着 10 分钟前的
///     "在线"当现在用，比说"状态未知"更误导；
///   · 404/405 记成"服务端不支持"，之后不再重试，避免每次进页面都撞一次；
///   · 同一个 uid 同时只发一个请求，且 30 秒节流（见 [PresenceThrottle]）。
///
/// 这个类不轮询：什么时候查由聊天页决定（打开 / 回前台）。
class PeerPresenceController extends ChangeNotifier {
  PeerPresenceController({
    required PeerOnlineFetcher fetch,
    DateTime Function()? now,
    PresenceThrottle? throttle,
    PresenceCapabilityProbe? capabilityProbe,
  })  : _fetch = fetch,
        _now = now ?? DateTime.now,
        _throttle = throttle ?? PresenceThrottle(now: now),
        _capabilityProbe = capabilityProbe;

  final PeerOnlineFetcher _fetch;
  final DateTime Function() _now;
  final PresenceThrottle _throttle;
  final PresenceCapabilityProbe? _capabilityProbe;

  final Map<int, PeerPresenceSnapshot> _snapshots = {};
  final Set<int> _inFlight = {};
  final Set<int> _unsupported = {};

  bool _capabilityKnown = false;
  bool _capabilitySupported = true;
  Future<bool>? _capabilityPending;
  bool _disposed = false;

  /// 当前缓存的快照（没查过就是 null）。
  PeerPresenceSnapshot? snapshotFor(int uid) => _snapshots[uid];

  /// 服务端是否已被判定为不支持在线状态。
  bool isUnsupported(int uid) => _unsupported.contains(uid);

  /// 查询一次。被节流 / 正在请求 / 已知不支持时直接返回。
  Future<void> refresh(int uid) async {
    if (_disposed || uid <= 0) return;
    if (_unsupported.contains(uid)) return;
    if (_inFlight.contains(uid)) return;
    // 先占坑再判断能力，避免"能力探测期间连点两次"发出两条请求。
    if (!_throttle.take(uid)) return;
    _inFlight.add(uid);
    try {
      if (!await _capabilitiesAllow()) {
        if (_disposed) return;
        _unsupported.add(uid);
        _publish(PeerPresenceSnapshot.unknown(uid, fetchedAt: _now(), supported: false));
        return;
      }
      final result = await _fetch(uid);
      if (_disposed) return;
      if (isPresenceUnsupported(result)) {
        _unsupported.add(uid);
        _publish(PeerPresenceSnapshot.unknown(uid, fetchedAt: _now(), supported: false));
        return;
      }
      _publish(PeerPresenceSnapshot.fromResult(uid, result, now: _now));
    } catch (_) {
      // 解析异常 / 意外错误：界面只该看到"状态未知"，不该看到红屏。
      if (!_disposed) {
        _publish(PeerPresenceSnapshot.unknown(uid, fetchedAt: _now()));
      }
    } finally {
      _inFlight.remove(uid);
    }
  }

  /// 登出时清干净：换账号后不能拿上一个人的状态。
  void clear() {
    _snapshots.clear();
    _inFlight.clear();
    _unsupported.clear();
    _throttle.clear();
    _capabilityKnown = false;
    _capabilitySupported = true;
    _capabilityPending = null;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _publish(PeerPresenceSnapshot snapshot) {
    if (_disposed) return;
    _snapshots[snapshot.uid] = snapshot;
    notifyListeners();
  }

  Future<bool> _capabilitiesAllow() async {
    final probe = _capabilityProbe;
    if (probe == null) return true;
    if (_capabilityKnown) return _capabilitySupported;
    final pending = _capabilityPending ??= _probeCapabilities(probe);
    return pending;
  }

  Future<bool> _probeCapabilities(PresenceCapabilityProbe probe) async {
    bool supported;
    try {
      supported = await probe();
    } catch (_) {
      // 探测失败不代表不支持，放行让真正的请求决定。
      supported = true;
    }
    _capabilityKnown = true;
    _capabilitySupported = supported;
    _capabilityPending = null;
    return supported;
  }
}
