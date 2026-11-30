/// 「正在输入」上报器。
///
/// 为什么单独一个类：这条状态上报的难点全在时序上 ——
///   · 节流：续期至少间隔 2 秒，打字再快也不许每键一发；
///   · 租约：8 秒自然过期，用户一直聚焦但不动手键盘，服务端也得自己熄灯；
///   · 去重：同一个状态不重复发（失焦两次只发一条 false）。
/// 这三件事揉进聊天页的 build 和事件回调里就没法测，所以抽成一个
/// **不碰 Flutter、不碰 Timer、不碰 socket** 的纯逻辑类：
/// 时间从注入的 [now] 取，发送走注入的 [send]。
///
/// 与协议对齐（服务端 ws.go / 1005 并行开发中）：
///   · 上行 `cmd=1005`，data `{"cid", "typing", "ttl_ms"}`；
///   · 只发状态，**不上传草稿、按键内容或正文**；
///   · fire-and-forget，不等 ACK，发失败静默丢弃（下一次续期自然会再试）。
library;

/// 一条 typing 上报：`(cid, typing, ttlMs)`。
typedef TypingSender = void Function(String cid, bool typing, int ttlMs);

/// 会话 id 是否值得发一次 typing。
///
/// 服务端按 cid 找会话，本地脏 id（空串、带空白、带控制字符、超长）
/// 发过去只会换来一条 400 日志和一次无谓的重连风险，不如在客户端就挡掉。
bool isTypingTargetValid(String? cid) {
  if (cid == null) return false;
  if (cid.isEmpty || cid.length > 128) return false;
  // 空白和控制字符一律不收：cid 是 `c2c_1_3` / `g_7` 这种，夹了空白
  // 只可能是本地拼错了，发过去也是 400。
  for (final unit in cid.codeUnits) {
    if (unit <= 0x20 || unit == 0x7f) return false;
  }
  return true;
}

/// 「正在输入」的上报状态机。一次聊天页一个实例。
///
/// 典型调用顺序（由聊天页驱动）：
/// ```
/// reporter.bind(cid);          // 进页面
/// reporter.focusGained();      // 输入框获焦（空输入框也算）
/// reporter.onEdit();           // onChanged / 粘贴，节流后自动续期
/// reporter.focusLost();        // 失焦
/// reporter.suspend();          // 退到后台
/// reporter.resume();           // 回到前台（仍聚焦才续）
/// reporter.stop();             // 离开页面 / 登出 / dispose
/// ```
class TypingReporter {
  TypingReporter({
    required TypingSender send,
    DateTime Function()? now,
    this.renewInterval = defaultRenewInterval,
    this.ttl = defaultTtl,
  })  : _send = send,
        _now = now ?? DateTime.now {
    assert(renewInterval > Duration.zero, '续期间隔必须为正');
    assert(ttl >= renewInterval, '租约至少要覆盖一个续期周期');
  }

  /// 续期最小间隔。服务端按 2 秒粒度刷新「输入中」，更快没意义。
  static const Duration defaultRenewInterval = Duration(seconds: 2);

  /// 租约。最后一次 true 之后 8 秒，服务端必须自己把状态熄掉 ——
  /// 客户端不为此专门发一条 false（发不了就靠租约兜底）。
  static const Duration defaultTtl = Duration(seconds: 8);

  final TypingSender _send;
  final DateTime Function() _now;

  /// 两条 true 之间的最小间隔。
  final Duration renewInterval;

  /// 一条 true 的有效期。
  final Duration ttl;

  String? _cid;
  bool _focused = false;

  /// 最后一次上报 true 的时间；null 表示"服务端那边不该再显示输入中"。
  ///
  /// 发送失败也照样记时间：否则每次 onChanged 都会重试，正是要避开的
  /// 重试轰炸。失败的那一条由下一次续期补上。
  DateTime? _lastTrueAt;

  /// 上报时带上的租约毫秒数。
  int get ttlMs => ttl.inMilliseconds;

  /// 当前绑定的会话。
  String? get cid => _cid;

  /// 输入框是否处于聚焦态。
  bool get isFocused => _focused;

  /// 服务端此刻是否应当显示「正在输入」（租约未过期）。
  bool get isTyping {
    final last = _lastTrueAt;
    if (last == null) return false;
    return _now().difference(last) < ttl;
  }

  /// 绑定会话。换会话时先给旧会话补一条 false，再切换。
  ///
  /// 非法 cid 一律按"没有会话"处理：宁可不发，也不要把脏 id 甩给服务端。
  void bind(String? cid) {
    final next = isTypingTargetValid(cid) ? cid : null;
    if (next == _cid) return;
    _flushFalse(); // 旧会话先收干净，再换
    _cid = next;
    _lastTrueAt = null;
  }

  /// 输入框获焦：立刻上报 true（空输入框也算 —— 光标在那儿就是"在打字"）。
  ///
  /// 已经在同一个租约里就不重复发（焦点可能因为点击同一输入框抖动一次）。
  void focusGained() {
    _focused = true;
    if (isTyping) return;
    _reportTrue();
  }

  /// 用户输入 / 粘贴 / 编辑：续期。
  ///
  /// 距上次上报不足 [renewInterval] 就跳过；超过 [ttl] 之后再编辑
  /// （租约已经自然过期）会重新进入 typing —— 这两件事都是同一条判断。
  void onEdit() {
    if (!_focused) return;
    final last = _lastTrueAt;
    if (last != null && _now().difference(last) < renewInterval) return;
    _reportTrue();
  }

  /// 失焦：立刻上报 false（只报一次，重复失焦不重复发）。
  void focusLost() {
    _focused = false;
    _flushFalse();
  }

  /// 退到后台（AppLifecycleState 非 resumed）：上报 false。
  ///
  /// 保留 `_focused`：回前台时如果还聚焦在输入框上，[resume] 会重新点亮。
  void suspend() => _flushFalse();

  /// 回到前台。仍聚焦才续上，否则什么都不做。
  void resume() {
    if (!_focused || _cid == null) return;
    if (isTyping) return; // 已经亮着，同一个状态不重复发
    _reportTrue();
  }

  /// 连接断了：把租约当成已结束，重连后下一次编辑会重新发 true。
  ///
  /// false 照样尝试发一次 —— 连接已经没了就发不出去，静默丢弃即可。
  void connectionLost() => _flushFalse();

  /// 离开页面 / 登出 / dispose：收干净并解绑。
  ///
  /// 幂等：没有活的租约就不再发（避免和 [focusLost] 重复），
  /// 所以 dispose 里无条件调一次是安全的。
  void stop() {
    _focused = false;
    _flushFalse();
    _cid = null;
  }

  void _reportTrue() {
    final cid = _cid;
    if (cid == null) return;
    _lastTrueAt = _now();
    _deliver(cid, true);
  }

  /// 上报 false：只有"刚才确实报过 true"才发，这就是状态去重。
  void _flushFalse() {
    final cid = _cid;
    final wasTyping = _lastTrueAt != null;
    _lastTrueAt = null;
    if (cid == null || !wasTyping) return;
    _deliver(cid, false);
  }

  void _deliver(String cid, bool typing) {
    try {
      _send(cid, typing, ttlMs);
    } catch (_) {
      // 发送失败静默丢弃：不重试、不排队、不弹提示。
      // 下一次续期会把状态重新带过去，重试轰炸只会把电池和带宽一起赔进去。
    }
  }
}
