import 'package:flutter/foundation.dart';

import '../data/api.dart';
import '../data/server_status.dart';

/// 服务器状态页的拉取与保留策略。
///
/// 只做数据，不管 Timer：刷新节奏由页面控制（打开时 / 回前台 / 每 30 秒），
/// 这样纯逻辑可以单测，也不会出现"页面关了还在刷"。
///
/// 失败时**保留上一份快照**并置 [failed]：状态页上突然一片空白，比数字旧一点
/// 更糟 —— 用户会以为服务器没了。页面据此标「采样时间 / 已过期」。
class ServerStatusController extends ChangeNotifier {
  ServerStatusController({
    required Future<ApiResult> Function() fetchStatus,
    required Future<ApiResult> Function() fetchNotices,
    DateTime Function()? now,
    this.staleAfter = ServerStatusSnapshot.defaultMaxAge,
  })  : _fetchStatus = fetchStatus,
        _fetchNotices = fetchNotices,
        _now = now ?? DateTime.now;

  final Future<ApiResult> Function() _fetchStatus;
  final Future<ApiResult> Function() _fetchNotices;
  final DateTime Function() _now;

  /// 多久没刷新算过期。默认 90 秒 = 三个刷新周期。
  final Duration staleAfter;

  ServerStatusSnapshot? _snapshot;
  bool _loading = false;
  bool _refreshing = false;
  bool _failed = false;
  String? _error;
  DateTime? _lastAttemptAt;
  bool _disposed = false;

  /// 最近一份**成功**的数据。失败时不会被清空。
  ServerStatusSnapshot? get snapshot => _snapshot;

  /// 首次加载（还没有任何数据）。
  bool get loading => _loading;

  /// 正在刷新（已有数据时）。
  bool get refreshing => _refreshing;

  /// 最近一次刷新是否失败。
  bool get failed => _failed;

  String? get error => _error;

  DateTime? get lastAttemptAt => _lastAttemptAt;

  bool get hasData => _snapshot != null;

  /// 当前展示的数据是否应标注「已过期」。
  bool get stale {
    final current = _snapshot;
    if (current == null) return false;
    if (_failed) return true;
    return current.isStale(_now(), maxAge: staleAfter);
  }

  /// 刷新一次。并发调用会被忽略（手动连点 / 定时器撞上）。
  Future<void> refresh() async {
    if (_disposed || _refreshing) return;
    _refreshing = true;
    if (_snapshot == null) _loading = true;
    _lastAttemptAt = _now();
    notifyListeners();
    try {
      ApiResult status;
      try {
        status = await _fetchStatus();
      } catch (_) {
        status = ApiResult.failure('状态请求失败', null, ApiErrorKind.network);
      }
      if (_disposed) return;
      if (!status.ok || status.data == null) {
        _failed = true;
        _error = status.message ?? '状态暂不可用';
        return;
      }

      // 通知是附加信息：它失败不该拖垮整页状态。
      Map<String, dynamic>? noticesPayload;
      try {
        final notices = await _fetchNotices();
        if (notices.ok) noticesPayload = notices.data;
      } catch (_) {
        noticesPayload = null;
      }
      if (_disposed) return;

      var next = ServerStatusSnapshot.fromStatus(
        status.data!,
        noticesPayload: noticesPayload,
        fetchedAt: _now(),
      );
      final previous = _snapshot;
      if (noticesPayload == null && previous != null && previous.notices.isNotEmpty) {
        next = next.copyWithNotices(
          previous.notices,
          provided: previous.noticesProvided,
          stale: true,
        );
      }
      _snapshot = next;
      _failed = false;
      _error = null;
    } finally {
      if (!_disposed) {
        _refreshing = false;
        _loading = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
