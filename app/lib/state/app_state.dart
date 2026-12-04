import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show AppLifecycleState, ThemeMode, WidgetsBinding;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../core/diagnostics.dart';
import '../core/message_notifications.dart';
import '../core/config.dart';
import '../core/device.dart';
import '../core/typing_reporter.dart';
import '../data/api.dart';
import '../data/db.dart';
import '../data/history.dart';
import '../data/media.dart';
import '../data/models.dart';
import '../data/sticker.dart';
import '../data/sticker_import.dart';
import '../data/sticker_library.dart';
import '../data/ws.dart';
import 'peer_presence_controller.dart';

/// 连接状态。UI 只用它决定顶部横幅显示什么，**不决定能不能用**。
enum ConnState {
  /// 长连接在线
  online,

  /// 正在连（启动、重连中）
  connecting,

  /// 连不上 —— 离线模式，本地数据照常可用
  offline,
}

/// 应用状态：把 api / ws / db 串起来，页面只看这个。
///
/// 一条硬规则（这版改的核心）：
/// **连不上服务器不等于没登录。**
/// 只有服务端明确说 401/403（token 失效、密钥吊销、设备不匹配）才清除登录态。
/// 超时、断网、DNS 失败一律进离线模式，本地消息照常看、照常写（排队等重发）。
class AppState extends ChangeNotifier {
  final Api api = Api();

  /// 私聊在线状态。只读缓存；什么时候查由聊天页决定（打开 / 回前台），
  /// 30 秒节流在控制器里。群聊不会碰它。
  late final PeerPresenceController presence =
      PeerPresenceController(fetch: api.peerOnline);

  LocalDb db = LocalDb();
  String? _accountKey;
  String? get notificationAccount => _accountKey;
  final _processingPushes = <(LocalDb, String)>{};

  /// 表情库服务：跟着账号走（切账号/服务器后重建）。未登录时 null。
  StickerLibrary? _stickerLibrary;
  StickerLibrary? get stickerLibrary => _stickerLibrary;

  DeviceIdentity? device;
  WsClient? ws;

  Me? me;
  bool booting = true;

  /// 主题：跟随系统 / 强制浅色 / 强制深色。持久化在 shared_preferences。
  ThemeMode themeMode = ThemeMode.system;
  String? loginError;

  /// 「回车发送消息」。默认关闭 —— 保持老的"回车换行"，不偷袭习惯。
  bool enterToSend = false;

  /// 被服务端踢下线时留下的原因，登录页拿它显示一句话。
  String? kickNotice;

  /// 本次登录的位置（哪台设备 / 什么地址 / 什么时候），来自 /api/bootstrap。
  Map<String, dynamic>? loginInfo;

  /// 云端统计：好友 / 动态 / 群 / 未读
  Map<String, dynamic>? cloudStats;

  /// 防止连点两次登录把同一把密钥的会话挤掉
  bool _loggingIn = false;

  List<Conversation> conversations = [];
  List<Friend> friends = [];
  List<FriendRequest> friendRequests = [];
  WsState wsState = WsState.idle;
  ConnState conn = ConnState.connecting;

  /// 本机长连接**最近一次建立成功**的时刻。
  ///
  /// 记在 AppState 而不是状态页里：连接可能在页面打开之前就建好了，
  /// 用户在 10 分钟后打开状态页，看到的应该是「10 分钟前」而不是「尚无记录」。
  /// 断线重连成功会刷新它（WsClient 重连成功时同样会发 `live`）。
  DateTime? lastWsConnectedAt;

  /// 离线模式下最后一次成功同步的时间，用于横幅提示
  DateTime? lastOnlineAt;

  /// 服务端自报的版本，和客户端版本并排显示，方便一眼看出两端是否配套
  String? serverVersion;
  String? serverMilestone;

  /// 富媒体下载要带 token，这里透出给 UI 拼请求头
  String? token;

  final Map<String, List<ChatMessage>> _messageCache = {};
  final Map<String, HistoryState> _historyStates = {};
  final Map<String, bool Function()> _openChats = {};

  void watchOpenChat(String cid, bool Function() isVisible) {
    _openChats[cid] = isVisible;
  }

  void unwatchOpenChat(String cid, bool Function() isVisible) {
    if (_openChats[cid] == isVisible) _openChats.remove(cid);
  }

  Future<void> markLoadedMessagesRead(String cid) async {
    var seq = 0;
    for (final message in messagesOf(cid)) {
      if (message.seq > seq) seq = message.seq;
    }
    if (seq > 0) await markRead(cid, throughSeq: seq);
  }

  StreamSubscription? _pushSub;
  StreamSubscription? _ackSub;
  StreamSubscription? _wsStateSub;
  StreamSubscription? _reconnectSub;

  List<ChatMessage> messagesOf(String cid) => _messageCache[cid] ?? const [];

  HistoryState _historyState(String cid) =>
      _historyStates.putIfAbsent(cid, HistoryState.new);

  /// 还有更早的历史可以加载。
  bool hasOlderMessages(String cid) => _historyStates[cid]?.hasMoreOlder ?? false;

  bool olderMessagesLoading(String cid) => _historyStates[cid]?.loadingOlder ?? false;

  /// 更早一页加载失败的文案（null = 没失败）。
  String? olderMessagesError(String cid) => _historyStates[cid]?.olderError;

  /// 一次性的提示：服务端不支持历史分页，已经按旧模式加载。
  ///
  /// 用"取走即清"而不是 getter：聊天页每次重建都会读它，不清掉就会
  /// 每帧弹一次。
  bool takeLegacyHistoryNotice(String cid) {
    final state = _historyStates[cid];
    if (state == null || !state.legacyNoticePending) return false;
    state.legacyNoticePending = false;
    return true;
  }

  /// 把一批消息并进内存窗口：按 serverId / clientMsgId 去重，seq 升序。
  ///
  /// 所有写 `_messageCache` 的路径都走这里 —— 之前是
  /// `_messageCache[cid] = await db.messagesOf(cid)`，每来一条实时消息
  /// 就把整段历史重读一遍，消息一多就卡，还会把分页窗口整个推翻。
  void _mergeIntoCache(String cid, Iterable<ChatMessage> messages) {
    final current = _messageCache[cid];
    if (current == null && messages.isEmpty) return;
    _messageCache[cid] = mergeMessages(current ?? const [], messages);
  }

  /// 原地改一条已缓存的消息（ack / 失败 / 重发 / 撤回），保持窗口不乱。
  void _updateCachedMessage(
    String cid,
    String clientMsgId,
    ChatMessage Function(ChatMessage message) update,
  ) {
    final list = _messageCache[cid];
    if (list == null) return;
    final index = list.indexWhere((message) => message.clientMsgId == clientMsgId);
    if (index < 0) return;
    list[index] = update(list[index]);
    list.sort(compareMessages);
  }

  void _updateCachedByServerId(int serverId, ChatMessage Function(ChatMessage message) update) {
    for (final entry in _messageCache.entries) {
      final index = entry.value.indexWhere((message) => message.serverId == serverId);
      if (index < 0) continue;
      entry.value[index] = update(entry.value[index]);
      entry.value.sort(compareMessages);
      return;
    }
  }

  int _oldestCachedSeq(String cid) {
    var oldest = 0;
    for (final message in messagesOf(cid)) {
      if (message.seq <= 0) continue;
      if (oldest == 0 || message.seq < oldest) oldest = message.seq;
    }
    return oldest;
  }

  int _newestCachedSeq(String cid) {
    var newest = 0;
    for (final message in messagesOf(cid)) {
      if (message.seq > newest) newest = message.seq;
    }
    return newest;
  }

  /// 只给测试用：绕过 sqflite 直接往内存缓存里塞消息。
  ///
  /// 测试环境没有 sqflite 插件，而「群聊气泡显示发言人」这类逻辑必须能从
  /// ChatPage 一路渲染出来才算验证过，所以留一个显式的注入口。
  @visibleForTesting
  void debugSeedMessages(String cid, List<ChatMessage> list) {
    _messageCache[cid] = List<ChatMessage>.from(list)..sort(compareMessages);
    _historyState(cid)
      ..initialLoaded = true
      ..hasMoreOlder = false;
    notifyListeners();
  }

  /// 只给测试用：注入「更早一页」的取数，避免单测真的跑网络 / 数据库。
  @visibleForTesting
  Future<HistoryPage?> Function(String cid, int beforeSeq, int limit)? debugOlderPageLoader;

  /// 只给测试用：注入引用跳转时的补拉，避免单测真的跑网络。
  @visibleForTesting
  Future<HistoryPage?> Function(String cid, int beforeSeq, int limit)? debugQuotedPageLoader;

  /// 只给测试用：读分页状态（has_more / 旧版回退 / 错误）。
  @visibleForTesting
  HistoryState debugHistoryState(String cid) => _historyState(cid);

  /// 只给测试用：往窗口顶部插一页更早的消息。
  @visibleForTesting
  void debugPrependMessages(String cid, List<ChatMessage> messages) {
    _mergeIntoCache(cid, messages);
    notifyListeners();
  }

  Future<void> _openAccountCache(int uid, String alias) async {
    final key = sha256.convert(utf8.encode('${Config.httpBase}|$uid|$alias')).toString();
    if (_accountKey == key && db.isOpen) return;
    final previous = db;
    final next = LocalDb();
    await next.open(accountKey: key);
    db = next;
    _accountKey = key;
    _stickerLibrary = StickerLibrary(db: next, accountKey: key);
    _messageCache.clear();
    _historyStates.clear();
    conversations = await next.conversations();
    await previous.close();
  }

  bool get loggedIn => me != null;
  bool get online => conn == ConnState.online;

  // ─── 启动 ──────────────────────────────────────────────

  /// 启动顺序刻意让"本地优先"：先读缓存把 UI 放出来，再去连服务器。
  /// 断网时用户在 200ms 内就能看到会话列表，而不是卡在登录页转圈。
  Future<void> boot() async {
    if (Platform.isAndroid) {
      try {
        _backgroundReceiverRestored =
            await _systemPushChannel.invokeMethod<bool>('backgroundReceiverRestored') ?? false;
      } on MissingPluginException {
        // Older Android hosts cannot restore the service.
      }
    }
    device = await DeviceIdentity.load();
    await Config.load();
    await _loadTheme();
    await _loadEnterToSend();
    await _loadNotificationPreview();
    api.configure();

    final prefs = await SharedPreferences.getInstance();
    if (supportsCloseToTray && (prefs.getBool('close_to_tray') ?? false)) {
      closeToTray = await _applyCloseToTray(true);
    }
    // token 是凭据：先问平台安全存储，拿不到才明确降级到 prefs（见 _TokenStore）
    final token = await _TokenStore.instance.read();
    final expireAt = prefs.getInt('expire_at') ?? 0;
    final cachedMe = prefs.getString('me_json');

    final tokenUsable =
        token != null && token.isNotEmpty && DateTime.now().millisecondsSinceEpoch < expireAt * 1000;

    if (_backgroundReceiverRestored && (!tokenUsable || !backgroundReceiverEnabled)) {
      booting = false;
      await _stopBackgroundReceiver();
      return;
    }

    if (tokenUsable) {
      api.setCredentials(token: token, deviceId: device!.deviceId);
      this.token = token;
      if (cachedMe != null) {
        try {
          me = Me.fromJson(jsonDecode(cachedMe) as Map<String, dynamic>);
        } catch (_) {}
      }

      // 有缓存就先把界面放出来
      if (me != null) {
        await _openAccountCache(me!.uid, me!.alias);
        booting = false;
        notifyListeners();
      }

      // 后台校验，不阻塞 UI
      unawaited(_verifyAndConnect(token));
    }

    if (me == null) {
      // 没有可用登录态
      booting = false;
      notifyListeners();
    }
  }

  /// 把云端资料整份盖回本地。
  ///
  /// 单位置登录之后，"换设备还能看到自己的头像/名字/空间"只能靠这一步，
  /// 不能指望本地缓存 —— 新设备上根本没有缓存。
  Future<void> _applyBootstrap() async {
    final identity = token;
    final r = await api.bootstrap();
    if (!r.ok || r.data == null || token != identity) return;
    final body = r.data!;

    final u = body['user'];
    if (u is Map<String, dynamic>) {
      final profile = Me.fromJson(u);
      await _openAccountCache(profile.uid, profile.alias);
      me = profile;
      await _cacheMe();
    }
    final server = body['server'];
    if (server is Map) {
      serverVersion = server['version'] as String? ?? serverVersion;
      serverMilestone = server['milestone'] as String? ?? serverMilestone;
    }
    final login = body['login'];
    loginInfo = login is Map ? login.cast<String, dynamic>() : null;
    final stats = body['stats'];
    cloudStats = stats is Map ? stats.cast<String, dynamic>() : null;
    notifyListeners();
  }

  /// 探服务端版本。失败就算了，不影响任何功能。
  Future<void> _probeServerVersion() async {
    final r = await api.version();
    if (r.ok && r.data != null) {
      serverVersion = r.data!['version'] as String?;
      serverMilestone = r.data!['milestone'] as String?;
      notifyListeners();
    }
  }

  /// 静默校验 + 建连。这是唯一会清除登录态的地方。
  Future<void> _verifyAndConnect(String token) async {
    unawaited(_probeServerVersion());
    await _applyBootstrap();
    if (this.token != token) return;
    final r = await api.me();
    if (this.token != token) return;

    if (r.ok && r.data != null) {
      final profile = Me.fromJson(r.data!);
      await _openAccountCache(profile.uid, profile.alias);
      me = profile;
      await _cacheMe();
      lastOnlineAt = DateTime.now();
      notifyListeners();
      await _startRealtime(token);
      if (_backgroundReceiverRestored) {
        _backgroundReceiverRestored = false;
        await _resyncAfterReconnect();
      } else {
        await refreshConversations();
      }
      await refreshFriends();
      await refreshFriendRequests();
      await refreshGroupInvites();
      await pullEvents();
      return;
    }

    if (r.shouldLogout) {
      // 服务端明确拒绝 —— 真的没得救了
      await _clearCredentials();
      me = null;
      conn = ConnState.offline;
      notifyListeners();
      return;
    }

    if (_backgroundReceiverRestored && backgroundReceiverEnabled) {
      _backgroundRestoreRetry?.cancel();
      _backgroundRestoreRetry = Timer(const Duration(seconds: 30), () {
        if (this.token == token && backgroundReceiverEnabled) {
          unawaited(_verifyAndConnect(token));
        }
      });
    }

    // 网络问题：保留登录态，进离线模式。本地数据照常用.
    conn = ConnState.offline;
    notifyListeners();
    // 用本地缓存恢复列表
    if (db.isOpen) conversations = await db.conversations();
    notifyListeners();
  }

  // ─── 登录 ──────────────────────────────────────────────

  Future<bool> login(String key, {String? customId, String? password}) async {
    if (_loggingIn) return false;
    _loggingIn = true;
    loginError = null;
    kickNotice = null;
    notifyListeners();
    try {
      return await _loginInner(key, customId: customId, password: password);
    } finally {
      _loggingIn = false;
    }
  }

  Future<bool> _loginInner(String key, {String? customId, String? password}) async {
    final d = device!;
    api.configure();

    final res = await api.login(
      key: key,
      customId: customId,
      password: password,
      deviceId: d.deviceId,
      deviceFingerprint: d.fingerprint,
      deviceName: d.name,
      platform: d.platform,
      deviceClass: d.deviceClass,
    );

    if (!res.ok || res.data == null) {
      loginError = res.message ?? '登录失败';
      notifyListeners();
      return false;
    }

    final body = res.data!;
    serverVersion = body['server_version'] as String?;
    serverMilestone = body['milestone'] as String?;
    final token = body['token'] as String;
    final deviceId = body['device_id'] as String? ?? '';

    // 服务端分配（或重新分配）的 device_id 必须立刻落盘
    if (deviceId.isNotEmpty) {
      device = device!.copyWith(deviceId: deviceId);
      await DeviceIdentity.saveDeviceId(deviceId);
    }

    api.setCredentials(token: token, deviceId: deviceId);
    this.token = token;

    final prefs = await SharedPreferences.getInstance();
    // 凭据只走 _TokenStore：平台安全存储优先，降级到 prefs 时它会记一笔
    await _TokenStore.instance.write(token);
    await prefs.setInt('uid', body['uid'] as int);
    await prefs.setInt('expire_at', body['expire_at'] as int);

    await _openAccountCache(body['uid'] as int, body['alias'] as String? ?? '');
    me = Me(
      uid: body['uid'] as int,
      alias: body['alias'] as String? ?? '',
      displayName: body['display_name'] as String? ?? '',
      deviceName: d.name,
      platform: d.platform,
      status: 1,
    );
    await _cacheMe();

    // 云端资料是权威的：名字 / 头像 / 签名 / 空间统计整份盖回来
    await _applyBootstrap();

    lastOnlineAt = DateTime.now();
    await _startRealtime(token);
    await refreshConversations();
    await refreshFriends();
    await refreshFriendRequests();
    await refreshGroupInvites();
    await pullEvents();
    notifyListeners();
    return true;
  }

  Future<void> _cacheMe() async {
    if (me == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'me_json',
      jsonEncode({
        'uid': me!.uid,
        'alias': me!.alias,
        'custom_id': me!.customId,
        'custom_id_next_change_at': me!.customIdNextChangeAt,
        'display_name': me!.displayName,
        'device_name': me!.deviceName,
        'platform': me!.platform,
        'status': me!.status,
      }),
    );
  }

  Future<void> _startRealtime(String token) async {
    final deviceId = device?.deviceId ?? '';
    if (deviceId.isEmpty) {
      // 极少数情况：服务端没下发 device_id，长连接建不起来
      conn = ConnState.offline;
      notifyListeners();
      return;
    }

    // 换连接：旧连接上的「输入中」会跟着连接一起消失，先收尾再换。
    activeTyping?.connectionLost();
    ws?.dispose();
    ws = WsClient(token: token, deviceId: deviceId);

    _wsStateSub = ws!.states.listen((s) {
      Diagnostics.add('websocket.state', {'state': s.name});
      wsState = s;
      conn = switch (s) {
        WsState.live => ConnState.online,
        WsState.connecting || WsState.reconnecting => ConnState.connecting,
        _ => ConnState.offline,
      };
      // 连接掉了「输入中」就没人能看见，也没法补发 false：
      // 把上报器的租约当成已结束，重连后用户再动键盘会重新点亮。
      if (s != WsState.live) activeTyping?.connectionLost();
      if (conn == ConnState.online) lastOnlineAt = DateTime.now();
      // 状态页的「最近连通」用这条记录：连接建立成功（含重连成功）的时刻。
      if (s == WsState.live) {
        lastWsConnectedAt = DateTime.now();
        unawaited(_flushStickerQueue());
      }
      notifyListeners();
    });

    _pushSub = ws!.pushes.listen(_onPush);
    _ackSub = ws!.acks.listen(_onAck);

    // 重连成功 → 让上层补投影。客户端不知道自己断线期间错过了哪些推送，
    // 所以补数据这件事必须回到 AppState 来做（见 _resyncAfterReconnect）。
    await _reconnectSub?.cancel();
    _reconnectSub = ws!.reconnects.listen((_) {
      unawaited(_resyncAfterReconnect());
      unawaited(_refreshSystemPush());
    });

    unawaited(_startBackgroundReceiver());
    await ws!.connect();
    unawaited(_refreshSystemPush());
  }

  /// 重连成功后的对账。
  ///
  /// 服务端不会替断线的客户端缓存推送，所以三样"投影"必须重拉：
  ///   1. 未读：服务端是权威值 → refreshConversations
  ///   2. 撤回：撤回是消息状态 → 对本地有缓存的会话按本地最大 seq 重拉增量
  ///   3. 离线事件（好友 / 群 / 邀请变更）→ pullEvents（自带游标，天然增量）
  ///
  /// 第 2 步只补本地缓存里出现过的会话：没打开过的会话本地没有 seq 基准，
  /// 它们的"最后一条 / 未读"由第 1 步的会话列表对齐，内容等用户打开时再拉。
  Future<void> refreshAfterResume() async {
    if (me == null || token == null) return;
    unawaited(_startBackgroundReceiver());
    unawaited(_refreshSystemPush());
    await ws?.reconnectIfStale();
    await _resyncAfterReconnect();
  }

  Future<void>? _resyncTask;

  Future<void> _resyncAfterReconnect() async {
    if (!db.isOpen) return;
    if (_resyncTask case final running?) {
      await running;
      return;
    }
    final task = _resyncAccount(db);
    _resyncTask = task;
    try {
      await task;
    } finally {
      if (_resyncTask == task) _resyncTask = null;
    }
  }

  Future<void> _resyncAccount(LocalDb database) async {
    final previous = {for (final conversation in conversations) conversation.id: conversation.lastSeq};
    final visibleHistory = _messageCache.keys.toSet();
    try {
      await pullEvents();
      if (database != db) return;
      await refreshConversations();
      if (database != db) return;
      for (final conversation in conversations.toList()) {
        final cid = conversation.id;
        final knownSeq = previous[cid] ?? conversation.lastReadSeq;
        final advanced = conversation.lastSeq > knownSeq;
        if (!visibleHistory.contains(cid) && !advanced) continue;
        await loadMessages(
          cid,
          notifyAfter: advanced && !conversation.isMuted
              ? (knownSeq > conversation.lastReadSeq ? knownSeq : conversation.lastReadSeq)
              : null,
        );
        if (database != db) return;
        if (_openChats[cid]?.call() == true) await markLoadedMessagesRead(cid);
      }
      notifyListeners();
    } catch (error) {
      Diagnostics.add('resync.failed', {'type': error.runtimeType.toString()});
    }
  }

  Future<void> logout() async {
    await _clearCredentials();
    me = null;
    loginInfo = null;
    cloudStats = null;
    _messageCache.clear();
    _historyStates.clear();
    // 换账号后不能拿上一个人的在线状态。
    presence.clear();
    conn = ConnState.offline;
    notifyListeners();
  }

  Future<void> _clearCredentials() async {
    _stickerRetry?.cancel();
    if (Platform.isAndroid && systemPushEnabled) {
      final pending = _systemPushTask;
      _systemPushGeneration++;
      _lastSystemPushAttempt = null;
      _systemPushResult = null;
      if (pending != null) await pending;
      await _removeSystemPush();
    }
    // 登出前最后一件和连接有关的事：把「正在输入」熄掉。
    // 连接一关，这条 false 就永远发不出去了，而对面会一直看到"在输入"。
    activeTyping?.stop();
    activeTyping = null;
    await _pushSub?.cancel();
    await _ackSub?.cancel();
    await _wsStateSub?.cancel();
    await _reconnectSub?.cancel();
    ws?.dispose();
    ws = null;
    api.clear();
    token = null;
    _accountKey = null;
    _stickerLibrary = null;
    _openChats.clear();
    final previous = db;
    db = LocalDb();
    conversations = [];
    _messageCache.clear();
    _historyStates.clear();
    friends = [];
    friendRequests = [];
    groupInvites = [];
    posts = [];
    await previous.close();
    await _TokenStore.instance.delete();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('uid');
    await prefs.remove('expire_at');
    await prefs.remove('me_json');
    if (Platform.isAndroid && backgroundReceiverEnabled) {
      await _stopBackgroundReceiver();
    }
  }

  /// 用户手动重试连接（离线横幅上的按钮）
  Future<void> retryConnect() async {
    final token = await _TokenStore.instance.read();
    if (token == null || token.isEmpty) return;
    conn = ConnState.connecting;
    notifyListeners();

    api.setCredentials(token: token, deviceId: device?.deviceId ?? '');
    final r = await api.me();
    if (r.ok && r.data != null) {
      final profile = Me.fromJson(r.data!);
      await _openAccountCache(profile.uid, profile.alias);
      me = profile;
      await _cacheMe();
      lastOnlineAt = DateTime.now();
      await _startRealtime(token);
      await refreshConversations();
    } else if (r.shouldLogout) {
      await _clearCredentials();
      me = null;
    }
    notifyListeners();
  }

  // ─── 会话 ──────────────────────────────────────────────

  Future<void> refreshConversations() async {
    final database = db;
    if (!database.isOpen) return;
    final r = await api.conversations();
    if (database != db) return;
    if (r.ok && r.data != null) {
      final list = (r.data!['conversations'] as List?) ?? [];
      final serverIds = <String>{};
      for (final j in list) {
        final c = Conversation.fromJson(j as Map<String, dynamic>);
        serverIds.add(c.id);
        final local = await database.conversation(c.id);
        // 服务端是未读的权威，但本地正在发送的消息别丢预览
        if (local != null && local.lastSeq > c.lastSeq) {
          await database.updateConversationState(
            c.id,
            unread: c.unread,
            lastReadSeq: c.lastReadSeq,
            isPinned: c.isPinned,
            isMuted: c.isMuted,
          );
        } else {
          await database.upsertConversation(c);
        }
      }
      for (final local in await database.conversations()) {
        if (local.isGroup && !serverIds.contains(local.id)) {
          await database.removeConversation(local.id);
          if (database == db) _messageCache.remove(local.id);
        }
      }
      if (database == db) lastOnlineAt = DateTime.now();
    }
    final current = await database.conversations();
    if (database != db) return;
    conversations = current;
    notifyListeners();
  }

  /// 总未读（顶栏角标用）
  int get totalUnread =>
      conversations.fold(0, (sum, c) => sum + (c.isMuted ? 0 : c.unread));

  // ─── 空间 ──────────────────────────────────────────────

  List<Post> posts = [];
  bool feedLoading = false;

  Future<void> refreshFeed({bool mine = false}) async {
    feedLoading = true;
    notifyListeners();
    final r = await api.feed(scope: mine ? 'mine' : 'all');
    if (r.ok && r.data != null) {
      posts = ((r.data!['posts'] as List?) ?? [])
          .map((e) => Post.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    feedLoading = false;
    notifyListeners();
  }

  /// 给动态上传一张图，返回 file_id（失败返回 null）
  Future<String?> uploadForPost(String path) async {
    final md5sum = await Media.md5Of(path);
    if (md5sum != null) {
      final f = File(path);
      final chk = await api.fileCheck(md5sum, await f.length());
      if (chk.ok && chk.data?['hit'] == true) {
        return chk.data!['file']['id'] as String?;
      }
    }
    final up = await api.uploadFile(path, md5: md5sum);
    if (up.ok && up.data?['file'] != null) {
      return up.data!['file']['id'] as String?;
    }
    return null;
  }

  Future<String?> publishPost(String content, {List<String> images = const []}) async {
    final r = await api.createPost(content, images: images);
    if (!r.ok) return r.message ?? '发布失败';
    await refreshFeed();
    return null;
  }

  Future<void> likePost(Post p) async {
    // 乐观更新：点赞不该等网络
    final idx = posts.indexWhere((x) => x.id == p.id);
    if (idx >= 0) {
      final next = !p.liked;
      posts[idx] = p.copyWith(
        liked: next,
        likeCount: p.likeCount + (next ? 1 : -1),
      );
      notifyListeners();
    }
    final r = await api.toggleLike(p.id);
    if (r.ok && r.data != null) {
      final idx2 = posts.indexWhere((x) => x.id == p.id);
      if (idx2 >= 0) {
        posts[idx2] = posts[idx2].copyWith(
          liked: r.data!['liked'] as bool? ?? false,
          likeCount: r.data!['like_count'] as int? ?? 0,
        );
        notifyListeners();
      }
    }
  }

  Future<String?> commentOn(int postId, String content, {int? replyTo}) async {
    final r = await api.addComment(postId, content, replyTo: replyTo);
    if (!r.ok) return r.message ?? '评论失败';
    await refreshFeed();
    return null;
  }

  Future<void> deletePost(int id) async {
    await api.deletePost(id);
    posts.removeWhere((p) => p.id == id);
    notifyListeners();
  }

  // ─── 群资料 ────────────────────────────────────────────

  /// 改群名 / 公告 / 头像色
  Future<String?> updateGroup(int gid, {String? name, String? notice, String? avatar}) async {
    final r = await api.patchGroup(gid, name: name, notice: notice, avatar: avatar);
    if (!r.ok) return r.message ?? '修改失败';
    await refreshConversations();
    return null;
  }

  /// 建群。返回会话（建好后可直接跳进聊天页）
  Future<Conversation?> createGroup(String name, {List<int>? members}) async {
    final r = await api.createGroup(name, members: members);
    if (!r.ok || r.data == null) return null;
    final g = r.data!['group'] as Map<String, dynamic>;
    await refreshConversations();
    // 直接用服务端返回的群信息拼一个会话对象：db 里那条可能还没写（或写不全），
    // 拿它兜底会让建群后立刻点标题变成"打开 uid=群id 的资料页"。
    final cid = 'grp_${g['id']}';
    final cached = db.isOpen ? await db.conversation(cid) : null;
    return cached ??
        Conversation(
          id: cid,
          peerUid: g['id'] as int? ?? 0,
          peerAlias: '',
          peerName: (g['name'] as String?) ?? name,
          lastText: '',
          lastTime: 0,
          lastSeq: 0,
          kind: 2,
          memberCount: g['member_count'] as int? ?? 1,
          myRole: g['my_role'] as int? ?? 2,
          groupNo: (g['group_no'] as String?) ?? '',
          notice: (g['notice'] as String?) ?? '',
        );
  }

  /// 发图片：先秒传检查 → 未命中就上传 → 再发一条 kind=2 的消息。
  ///
  /// 消息体只带 file_id 和宽高，几百字节。把图片塞进消息包会把整个
  /// 长连接堵住——这是 M3 最重要的一条纪律。
  Future<String?> sendImage(String cid, String path, {void Function(double)? onProgress}) async {
    return _sendMedia(cid, path, MsgKind.image, onProgress: onProgress);
  }

  /// 发一条表情：复用图片上传/秒传，消息 content 额外带 sticker 元数据。
  /// [meta] 只带名称和描述，绝不带备注（备注是私密数据）。
  Future<String?> sendSticker(
    String cid,
    String path, {
    required StickerMeta meta,
    void Function(double)? onProgress,
  }) async {
    final database = db;
    final uid = me?.uid;
    if (uid == null || !database.isOpen) return '登录尚未就绪';
    if (!await File(path).exists()) return '表情文件不存在';
    if (database != db) return '账号已切换';
    final message = ChatMessage(
      clientMsgId: const Uuid().v4(),
      cid: cid,
      seq: 0,
      fromUid: uid,
      kind: MsgKind.image,
      content: jsonEncode({
        'pending_sticker_path': path,
        'name': meta.name,
        'desc': meta.desc,
      }),
      createdAt: DateTime.now().millisecondsSinceEpoch,
      state: MsgState.queued,
    );
    await database.upsertMessage(message);
    if (database != db) return '账号已切换';
    _mergeIntoCache(cid, [message]);
    Diagnostics.add('sticker.queued');
    notifyListeners();
    unawaited(_flushStickerQueue());
    return null;
  }

  final _flushingStickers = <LocalDb>{};
  final _stickerFlushPending = <LocalDb>{};
  Timer? _stickerRetry;
  static const _stickerDeferred = 'sticker_deferred';

  Map<String, dynamic>? _localSticker(ChatMessage message) {
    if (message.kind != MsgKind.image || message.serverId != null) return null;
    try {
      final data = jsonDecode(message.content);
      if (data is Map<String, dynamic> && data['pending_sticker_path'] is String) {
        return data;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<void> _flushStickerQueue() async {
    final database = db;
    if (!database.isOpen || ws?.state != WsState.live) return;
    if (!_flushingStickers.add(database)) {
      _stickerFlushPending.add(database);
      return;
    }
    try {
      while (database == db && ws?.state == WsState.live) {
        _stickerFlushPending.remove(database);
        final queued = await database.queuedStickers();
        if (database != db) break;
        if (queued.isEmpty) {
          if (_stickerFlushPending.contains(database)) continue;
          break;
        }
        final message = queued.first;
        final local = _localSticker(message);
        final error = local == null
            ? await _trySend(message.cid, message.clientMsgId, message.content,
                message.createdAt, kind: message.kind, queueOnTransportError: true)
            : await _sendMedia(
                message.cid, local['pending_sticker_path'] as String, message.kind,
                stickerMeta: StickerMeta(isSticker: true, name: local['name'] as String,
                  desc: local['desc'] as String),
                queued: message,
              );
        if (database != db) return;
        if (error == _stickerDeferred) {
          _retryQueuedStickers(database);
          return;
        }
        if (error != null) {
          await database.markFailed(message.clientMsgId);
          if (database != db) return;
          _updateCachedMessage(message.cid, message.clientMsgId,
            (current) => current.copyWith(state: MsgState.failed));
          Diagnostics.add('sticker.send_failed');
          notifyListeners();
        }
      }
    } catch (error) {
      Diagnostics.add('sticker.queue_error', {'type': error.runtimeType.toString()});
      _retryQueuedStickers(database);
    } finally {
      _stickerFlushPending.remove(database);
      _flushingStickers.remove(database);
    }
  }

  void _retryQueuedStickers(LocalDb database) {
    if (database != db || ws?.state != WsState.live) return;
    _stickerRetry?.cancel();
    _stickerRetry = Timer(const Duration(seconds: 8), () {
      if (database == db) unawaited(_flushStickerQueue());
    });
  }

  Future<String?> sendFile(String cid, String path, {void Function(double)? onProgress}) async {
    return _sendMedia(cid, path, MsgKind.file, onProgress: onProgress);
  }

  Future<String?> _sendMedia(
    String cid,
    String path,
    int kind, {
    StickerMeta? stickerMeta,
    ChatMessage? queued,
    void Function(double)? onProgress,
  }) async {
    final database = db;
    final file = File(path);
    if (!await file.exists()) return '文件不存在';
    final size = await file.length();

    onProgress?.call(0.05);

    // 1. 秒传
    final md5sum = await Media.md5Of(path);
    if (database != db) return '账号已切换';
    if (md5sum != null) {
      final chk = await api.fileCheck(md5sum, size);
      if (database != db) return '账号已切换';
      if (chk.ok && chk.data?['hit'] == true) {
        final f = chk.data!['file'] as Map<String, dynamic>;
        onProgress?.call(1);
        return _sendMediaMessage(cid, kind, f['id'] as String, size,
            width: f['width'] as int? ?? 0, height: f['height'] as int? ?? 0,
            name: file.uri.pathSegments.last,
            stickerMeta: stickerMeta, queued: queued);
      }
    }

    // 2. 上传
    var w = 0, h = 0;
    if (kind == MsgKind.image) {
      final (iw, ih) = await Media.imageSize(path);
      w = iw; h = ih;
    }
    if (database != db) return '账号已切换';
    final up = await api.uploadFile(path, md5: md5sum, width: w, height: h,
        onProgress: (p) => onProgress?.call(0.05 + p * 0.9));
    if (database != db) return '账号已切换';
    if (queued != null && up.kind == ApiErrorKind.network) return _stickerDeferred;
    if (!up.ok || up.data?['file'] == null) {
      return up.message ?? '上传失败';
    }
    final f = up.data!['file'] as Map<String, dynamic>;
    onProgress?.call(1);

    // 3. 发消息
    return _sendMediaMessage(cid, kind, f['id'] as String,
        f['size'] as int? ?? size,
        width: f['width'] as int? ?? w, height: f['height'] as int? ?? h,
        name: file.uri.pathSegments.last,
        stickerMeta: stickerMeta, queued: queued);
  }

  /// 发一条媒体消息。
  ///
  /// 返回是否真的送到服务端：WS 不在线、请求非 0 都算失败。以前这里是
  /// void，调用方无论如何都返回「成功」，表现就是「图片发出去了但对面
  /// 收不到，界面还不报错」。
  Future<String?> _sendMediaMessage(
    String cid,
    int kind,
    String fileId,
    int size, {
    required int width,
    required int height,
    required String name,
    StickerMeta? stickerMeta,
    ChatMessage? queued,
  }) async {
    final content = buildImageContent(
      fileId: fileId,
      name: name,
      size: size,
      width: width,
      height: height,
      stickerMeta: stickerMeta,
    );

    final database = db;
    final clientMsgId = queued?.clientMsgId ?? const Uuid().v4();
    final now = queued?.createdAt ?? DateTime.now().millisecondsSinceEpoch;

    final message = ChatMessage(
      clientMsgId: clientMsgId,
      cid: cid,
      seq: 0,
      fromUid: me!.uid,
      content: content,
      createdAt: now,
      state: queued == null ? MsgState.sending : MsgState.queued,
      kind: kind,
    );
    await database.upsertMessage(message);
    if (database != db) return '账号已切换';
    if (queued == null) {
      _mergeIntoCache(cid, [message]);
    } else {
      _updateCachedMessage(cid, clientMsgId, (_) => message);
    }
    notifyListeners();
    return _trySend(cid, clientMsgId, content, now, kind: kind,
        queueOnTransportError: queued != null);
  }

  // ─── 表情库 ────────────────────────────────────────────

  /// 大图页「元数据来源」显示模式的全局默认值。
  StickerSourceMode stickerSourceMode = StickerSourceMode.mine;

  Future<List<Sticker>> loadStickers({bool favoritesOnly = false}) async {
    if (!db.isOpen) return const [];
    return db.stickers(favoritesOnly: favoritesOnly);
  }

  /// 按 MD5 找本地表情资料（接收端显示用）。没找到返回 null。
  Future<Sticker?> stickerByMd5(String md5) async {
    if (!db.isOpen || md5.isEmpty) return null;
    return db.stickerByMd5(md5);
  }

  /// 从本地图片文件导入表情。返回分类汇总。
  Future<StickerImportReport> importStickers(
    List<String> paths, {
    String? indexJson,
  }) async {
    final lib = _stickerLibrary;
    if (lib == null) return StickerImportReport();
    final report = await lib.importFiles(paths, indexJson: indexJson);
    notifyListeners();
    return report;
  }

  /// 把收到的一张图片（本地缓存文件）收藏进表情库。
  Future<Sticker?> addReceivedSticker(
    String sourcePath, {
    String name = '',
    String desc = '',
    String source = '',
  }) async {
    final lib = _stickerLibrary;
    if (lib == null) return null;
    final s = await lib.addFromFile(sourcePath, name: name, desc: desc, source: source);
    if (s != null) notifyListeners();
    return s;
  }

  Future<void> renameSticker(Sticker s, String name) async {
    final next = s.copyWith(name: name.trim());
    await db.updateSticker(next);
    notifyListeners();
  }

  Future<void> updateStickerMeta(
    Sticker s, {
    String? name,
    String? desc,
    String? note,
    String? source,
  }) async {
    final next = s.copyWith(
      name: name ?? s.name,
      desc: desc ?? s.desc,
      note: note ?? s.note,
      source: source ?? s.source,
    );
    await db.updateSticker(next);
    notifyListeners();
  }

  Future<void> toggleStickerFavorite(Sticker s) async {
    await db.updateSticker(s.copyWith(favorite: !s.favorite));
    notifyListeners();
  }

  Future<void> removeSticker(Sticker s) async {
    final lib = _stickerLibrary;
    if (lib == null) return;
    await lib.delete(s);
    notifyListeners();
  }

  Future<void> clearStickers() async {
    final lib = _stickerLibrary;
    if (lib == null) return;
    await lib.clearAll();
    notifyListeners();
  }

  Future<File?> exportStickersZip() async {
    final lib = _stickerLibrary;
    if (lib == null) return null;
    return lib.exportZip();
  }

  /// 撤回一条消息。成功后本地立刻标记，不等服务端回推——
  /// 回推是给其他端的，本端不该有可见延迟。
  Future<bool> recall(String cid, ChatMessage m) async {
    final id = m.serverId;
    if (id == null) return false;
    final r = await api.recallMessage(cid, id);
    if (!r.ok) return false;
    await db.markRecalled(id);
    _updateCachedMessage(cid, m.clientMsgId, (message) => message.copyWith(recalled: true));
    notifyListeners();
    return true;
  }

  Future<String?> editMessage(ChatMessage message, String text) async {
    final database = db;
    final result = await api.editMessage(message, text);
    if (db != database) return '账号已切换';
    final row = result.data?['message'];
    if (!result.ok || row is! Map<String, dynamic>) {
      if (result.statusCode == 409 && message.serverId != null) {
        final latest = await api.getMessage(message.cid, message.serverId!);
        final updated = latest.data?['message'];
        if (latest.ok && updated is Map<String, dynamic>) {
          await _applyMessageEdit(database, ChatMessage.fromServer(updated));
        }
      }
      return result.statusCode == 404
          ? '当前服务器暂不支持编辑，或原消息已不存在'
          : result.message ?? '编辑失败，请重试';
    }
    await _applyMessageEdit(database, ChatMessage.fromServer(row));
    return null;
  }

  Future<void> _applyMessageEdit(LocalDb database, ChatMessage message) async {
    if (database != db || !database.isOpen || message.serverId == null) return;
    await database.upsertMessage(message);
    if (database != db) return;
    final previewChanged = await database.refreshEditedPreview(message);
    if (database != db) return;
    if (previewChanged) {
      final updated = await database.conversations();
      if (database != db) return;
      conversations = updated;
    }
    _updateCachedByServerId(message.serverId!, (current) => preferMessage(current, message));
    notifyListeners();
  }

  /// 有待处理的好友申请数
  int get pendingRequestCount =>
      friendRequests.where((r) => r.pending && r.toUid == (me?.uid ?? -1)).length;

  // ─── 好友 ──────────────────────────────────────────────

  Future<void> refreshFriends() async {
    final identity = token;
    final r = await api.friends();
    if (token != identity) return;
    if (r.ok && r.data != null) {
      final list = (r.data!['friends'] as List?) ?? [];
      friends = list.map((j) => Friend.fromJson(j as Map<String, dynamic>)).toList();
      notifyListeners();
    }
  }

  Future<void> refreshFriendRequests() async {
    final identity = token;
    final r = await api.friendRequests();
    if (token != identity) return;
    if (r.ok && r.data != null) {
      final list = (r.data!['requests'] as List?) ?? [];
      friendRequests =
          list.map((j) => FriendRequest.fromJson(j as Map<String, dynamic>)).toList();
      notifyListeners();
    }
  }

  /// 发好友申请。返回 (成功, 提示语)
  Future<(bool, String)> sendFriendRequest(String alias, {String message = ''}) async {
    final r = await api.sendFriendRequest(alias: alias, message: message);
    if (r.ok) {
      await refreshFriendRequests();
      await refreshGroupInvites();
      return (true, '申请已发送');
    }
    final msg = r.message ?? '发送失败';
    // 已经是好友 / 已申请过，都算"目标状态已达成"，不报错
    if (msg.contains('已经是好友') || msg.contains('已经发过')) {
      return (true, msg);
    }
    return (false, msg);
  }

  Future<bool> acceptRequest(int id) async {
    final r = await api.acceptFriendRequest(id);
    if (!r.ok) return false;
    await Future.wait([refreshFriendRequests(), refreshFriends()]);
    return true;
  }

  Future<bool> rejectRequest(int id) async {
    final r = await api.rejectFriendRequest(id);
    if (!r.ok) return false;
    await refreshFriendRequests();
    return true;
  }

  Future<bool> deleteFriend(int uid) async {
    final r = await api.deleteFriend(uid);
    if (!r.ok) return false;
    await refreshFriends();
    return true;
  }

  Future<bool> blockUser({int? uid, String? alias}) async {
    final r = await api.block(uid: uid, alias: alias);
    if (!r.ok) return false;
    await Future.wait([refreshFriends(), refreshConversations()]);
    return true;
  }

  // ─── 已读 / 会话状态 ────────────────────────────────────

  /// 进入聊天页时上报已读到当前最大 seq。
  /// 服务端算未读，本地只是镜像 —— 这样多端才能一致。
  Future<void> markRead(String cid, {int? throughSeq}) async {
    final database = db;
    if (!database.isOpen) return;
    final local = await database.conversation(cid);
    final seq = throughSeq ?? local?.lastSeq ?? 0;
    if (database != db || seq <= (local?.lastReadSeq ?? 0)) return;
    final r = await api.markRead(cid, seq);
    if (database != db || !r.ok || r.data?['state'] is! Map) return;

    final state = r.data!['state'] as Map;
    final confirmed = state['last_read_seq'] as int? ?? seq;
    final current = await database.conversation(cid);
    if (database != db || current == null || confirmed < current.lastReadSeq) return;
    await database.updateConversationState(
      cid,
      unread: state['unread'] as int? ?? 0,
      lastReadSeq: confirmed,
    );
    final updated = await database.conversations();
    if (database != db) return;
    conversations = updated;
    notifyListeners();
  }

  Future<void> setPinned(String cid, bool pinned) async {
    await db.updateConversationState(cid, isPinned: pinned);
    conversations = await db.conversations();
    notifyListeners();
    await api.patchConversation(cid, pinned: pinned);
  }

  Future<void> setMuted(String cid, bool muted) async {
    await db.updateConversationState(cid, isMuted: muted);
    conversations = await db.conversations();
    notifyListeners();
    await api.patchConversation(cid, muted: muted);
  }

  /// 邀请好友进群。
  ///
  /// 注意语义：这是**发邀请**，不是把人拽进来 —— 对方同意之后才入群。
  /// 所以这里返回的是"邀请了几个人"，不是"加了几个人"。
  Future<(int, String?)> inviteToGroup(int gid, List<int> uids) async {
    final r = await api.inviteMembers(gid, uids: uids);
    if (!r.ok) return (0, r.message ?? '邀请失败');
    final n = (r.data?['count'] as int?) ?? uids.length;
    return (n, null);
  }

  /// 我收到的待处理群邀请
  List<GroupInvite> groupInvites = [];

  Future<void> refreshGroupInvites() async {
    final r = await api.groupInvites();
    if (!r.ok || r.data == null) return;
    final list = (r.data!['invites'] as List?) ?? const [];
    groupInvites = list
        .whereType<Map>()
        .map((e) => GroupInvite.fromJson(e.cast<String, dynamic>()))
        .toList();
    notifyListeners();
  }

  /// 同意 / 拒绝群邀请。返回 null 表示成功。
  Future<String?> answerGroupInvite(GroupInvite inv, {required bool accept}) async {
    final r = accept
        ? await api.acceptGroupInvite(inv.id)
        : await api.rejectGroupInvite(inv.id);
    if (!r.ok) return r.message ?? '操作失败';
    groupInvites = groupInvites.where((e) => e.id != inv.id).toList();
    if (accept) await refreshConversations();
    notifyListeners();
    return null;
  }

  Future<Conversation?> openByAlias(String alias) async {
    final (conversation, _) = await openByAliasWithError(alias);
    return conversation;
  }

  Future<(Conversation?, String?)> openByAliasWithError(String alias) async {
    final database = db;
    final account = me;
    if (!database.isOpen || account == null) return (null, '登录尚未就绪，请稍后重试');
    final r = await api.resolveAlias(alias);
    if (database != db) return (null, '账号已切换，请重试');
    if (!r.ok || r.data == null) {
      if (r.kind == ApiErrorKind.network) {
        final shortCode = alias.trim().toLowerCase().replaceFirst(RegExp(r'^@'), '');
        for (final conversation in conversations) {
          if (!conversation.isGroup &&
              (conversation.peerCustomId == shortCode || conversation.peerAlias == shortCode)) {
            return (conversation, null);
          }
        }
      }
      return (null, r.message ?? '发起私聊失败');
    }

    final peer = Peer.fromJson(r.data!);
    final cid = c2cId(account.uid, peer.uid);

    var c = await database.conversation(cid);
    if (database != db) return (null, '账号已切换，请重试');
    if (c == null) {
      c = Conversation(
        id: cid,
        peerUid: peer.uid,
        peerAlias: peer.alias,
        peerCustomId: peer.customId,
        peerName: peer.displayName,
        lastText: '',
        lastTime: 0,
        lastSeq: 0,
      );
      await database.upsertConversation(c);
      if (database != db) return (null, '账号已切换，请重试');
      final updated = await database.conversations();
      if (database != db) return (null, '账号已切换，请重试');
      conversations = updated;
      notifyListeners();
    }
    if (!online) unawaited(ws?.reconnectIfStale() ?? Future<void>.value());
    return (c, null);
  }

  /// 打开会话时拉首屏：最近 10 条，不再整段搬。
  ///
  /// 新契约是 `?limit=10&latest=1` → `{messages, has_more}`；老服务端会
  /// 忽略这几个参数、按老样子返回 `{messages, max_seq}`（没有 `has_more`），
  /// 这时退回原来的 `after_seq` 全量行为，聊天页给一次非阻塞提示。
  Future<String?> loadMessages(String cid, {int? notifyAfter}) async {
    final database = db;
    // 本地库还没开（刚启动 / 测试环境）时不要抛：内存里可能已经有消息，
    // 直接用它渲染，比让页面崩掉好。
    if (!database.isOpen) {
      notifyListeners();
      return null;
    }

    final state = _historyState(cid);
    if (!state.initialLoaded) {
      // 只读最近一页 + 本地待发消息；整库读进内存会拖死首帧。
      Diagnostics.add('history.cache_read_begin');
      final local = await database.recentMessages(cid, limit: historyFirstPageSize);
      Diagnostics.add('history.cache_read_done', {'size': local.messages.length});
      if (database != db) return null;
      _mergeIntoCache(cid, local.messages);
      state.initialLoaded = true;
      // 服务端结论还没到，先允许上滑（本地有就从本地出）。
      state.hasMoreOlder = true;
      notifyListeners();
    }

    Diagnostics.add('history.http_begin', {'limit': historyFirstPageSize, 'latest': 1});
    ApiResult result;
    try {
      result = await api.messagesPage(cid, limit: historyFirstPageSize, latest: true);
    } catch (error) {
      Diagnostics.add('history.http_error', {'type': error.runtimeType.toString()});
      return '同步消息失败，请重试';
    }
    Diagnostics.add('history.http', {
      'status': result.statusCode,
      'kind': result.kind.name,
      'paged': result.data?.containsKey('has_more') ?? false,
    });
    if (database != db) return null;

    if (result.ok && result.data != null) {
      final page = HistoryPage.parse(result.data!);
      if (page.paged) {
        return _applyLatestPage(cid, page, notifyAfter: notifyAfter);
      }
      // 老服务端：没有 has_more，说明 limit/latest 被忽略了。
      _enterLegacyHistory(cid);
      // 这一份其实已经是历史数据了，先落库（错过通知也在这里补），
      // 再按旧模式把剩下的补完 —— 省掉一次重复请求。
      await _ingestRows(cid, page.messages, notifyAfter: notifyAfter, database: database);
      if (database != db) return null;
      return _loadLegacyHistory(cid, notifyAfter: notifyAfter);
    }

    if (_serverRejectedPaging(result)) {
      // 明确不认这套参数（400/404/405…）：按旧模式加载并提示一次。
      _enterLegacyHistory(cid);
      return _loadLegacyHistory(cid, notifyAfter: notifyAfter);
    }

    // 网络 / 5xx：本地那一页已经渲染了，能用 ws 补就补，补不了给可重试错误。
    if (await _catchUpViaWebSocket(cid)) return null;
    if (database != db) return null;
    return result.message ?? '同步消息失败，请重试';
  }

  /// 首屏 / 重连时的"最近一页"落库 + 合并，并补上中间断档。
  Future<String?> _applyLatestPage(
    String cid,
    HistoryPage page, {
    int? notifyAfter,
  }) async {
    final database = db;
    final state = _historyState(cid);
    final previousNewest = _newestCachedSeq(cid);
    await _ingestRows(cid, page.messages, notifyAfter: notifyAfter, database: database);
    if (database != db) return null;
    state.legacy = false;
    state.hasMoreOlder = page.hasMoreOlder;
    notifyListeners();

    // 离线太久时，"本地最新"和"最近一页"之间会断档：整页返回且这一页
    // 最早的 seq 已经超过本地最新，说明中间还有没落库的，用 after_seq 补。
    final oldestOfPage = page.oldestSeq;
    if (previousNewest > 0 &&
        oldestOfPage > previousNewest &&
        page.messages.length >= historyFirstPageSize) {
      return _fetchIncremental(
        cid,
        since: previousNewest,
        notifyAfter: notifyAfter,
        stopAt: oldestOfPage,
      );
    }
    return null;
  }

  /// 新分页状态的触发：服务端明说不支持。
  void _enterLegacyHistory(String cid) {
    final state = _historyState(cid);
    if (!state.legacy) {
      state.legacy = true;
      state.legacyNoticePending = true;
      Diagnostics.add('history.legacy_fallback');
    }
    // 旧模式一次把能拿的都拿了，没有"更早一页"可翻。
    state.hasMoreOlder = false;
  }

  /// 只认"不认这套参数"的状态码。
  ///
  /// 401/403 是登录态问题，不能当成"服务端不支持分页"糊过去；5xx 只是
  /// 这次挂了，下次重试还能用新协议。
  bool _serverRejectedPaging(ApiResult result) {
    if (result.ok) return false;
    return switch (result.statusCode) {
      400 || 404 || 405 || 410 || 422 || 501 => true,
      _ => false,
    };
  }

  /// 旧服务端：整段 `after_seq` 拉取（老行为），全量读进内存。
  Future<String?> _loadLegacyHistory(String cid, {int? notifyAfter}) async {
    final database = db;
    final since = await database.maxSeq(cid);
    final error = await _fetchIncremental(cid, since: since, notifyAfter: notifyAfter);
    if (database != db) return null;
    if (error == null) {
      final all = await database.messagesOf(cid);
      if (database != db) return null;
      _messageCache[cid] = all;
      notifyListeners();
    }
    return error;
  }

  /// 从 [since] 起按 `after_seq` 往后翻，直到追平服务端的 max_seq。
  ///
  /// [stopAt] 给了就在越过它时停 —— 用来补"首屏页与本地之间的断档"。
  Future<String?> _fetchIncremental(
    String cid, {
    required int since,
    int? notifyAfter,
    int? stopAt,
  }) async {
    final database = db;
    var cursor = since;
    String? error;
    while (database == db) {
      Diagnostics.add('history.http_begin', {'after': cursor});
      final result = await api.messages(cid, afterSeq: cursor);
      Diagnostics.add('history.http', {
        'status': result.statusCode,
        'kind': result.kind.name,
        'after': cursor,
      });
      if (database != db) return null;
      var page = result.data;
      if (!result.ok &&
          (result.kind == ApiErrorKind.network || (result.statusCode ?? 0) >= 500)) {
        final connection = ws;
        if (connection?.state == WsState.live) {
          final frame = await connection!.pull(cid, cursor);
          Diagnostics.add('history.websocket', {'code': frame['code']});
          if (database != db) return null;
          if (frame['code'] == 0) page = frame['data'] as Map<String, dynamic>?;
        }
      }
      final rows = page?['messages'];
      if (rows is! List) {
        error = result.message ?? '服务器返回的消息格式无效';
        break;
      }
      final parsed = <ChatMessage>[];
      var next = cursor;
      for (final row in rows) {
        if (row is! Map) continue;
        final message = ChatMessage.fromServer(row.cast<String, dynamic>());
        parsed.add(message);
        if (message.seq > next) next = message.seq;
      }
      await _ingestRows(cid, parsed, notifyAfter: notifyAfter, database: database);
      if (database != db) return null;
      final maxSeq = page?['max_seq'] as int? ?? next;
      Diagnostics.add('history.page', {
        'size': rows.length,
        'serverMax': maxSeq,
        'localMax': next,
      });
      if (stopAt != null && next >= stopAt) break;
      if (next <= cursor || next >= maxSeq) break;
      cursor = next;
    }
    return error;
  }

  /// 落库（幂等）+ 补通知 + 并进内存窗口。
  ///
  /// 通知只给"比 notifyAfter 新、别人发的、当前会话不可见"的那些：
  /// 重连补拉时用户已经看到的消息不该再响一次。
  Future<void> _ingestRows(
    String cid,
    List<ChatMessage> rows, {
    int? notifyAfter,
    required LocalDb database,
  }) async {
    final incoming = <ChatMessage>[];
    for (final message in rows) {
      if (notifyAfter != null &&
          message.seq > notifyAfter &&
          !message.recalled &&
          message.fromUid != me?.uid &&
          _openChats[cid]?.call() != true) {
        final key = (database, message.clientMsgId);
        if (_processingPushes.add(key)) {
          try {
            final existing =
                database.isOpen ? await database.hasMessage(message.clientMsgId) : false;
            if (database.isOpen) await database.upsertMessage(message);
            if (database != db) return;
            if (!existing && _openChats[cid]?.call() != true) {
              Diagnostics.add('notification.catchup', {'seq': message.seq});
              unawaited(_notifyMessage(message, catchup: true));
            }
          } finally {
            _processingPushes.remove(key);
          }
        }
      } else if (database.isOpen) {
        await database.upsertMessage(message);
        if (database != db) return;
      }
      incoming.add(message);
    }
    _mergeIntoCache(cid, incoming);
  }

  /// 接口挂了但长连接还活着时，从 ws 补一次（老行为，保留）。
  Future<bool> _catchUpViaWebSocket(String cid) async {
    final connection = ws;
    final database = db;
    if (connection == null || connection.state != WsState.live || !database.isOpen) {
      return false;
    }
    try {
      final since = await database.maxSeq(cid);
      final frame = await connection.pull(cid, since);
      Diagnostics.add('history.websocket', {'code': frame['code']});
      if (frame['code'] != 0) return false;
      final body = frame['data'];
      if (body is! Map) return false;
      final page = HistoryPage.parse(body.cast<String, dynamic>());
      if (page.messages.isEmpty) return false;
      await _ingestRows(cid, page.messages, database: database);
      if (database != db) return false;
      notifyListeners();
      return true;
    } catch (error) {
      Diagnostics.add('history.websocket_error', {'type': error.runtimeType.toString()});
      return false;
    }
  }

  /// 加载更早一页（聊天页滑到顶部附近时调用）。
  ///
  /// 顺序刻意先本地后服务端：本地缓存里已经有的历史不该再走网络；
  /// 只有本地也翻到底了才问服务端 `before_seq`。
  Future<String?> loadOlderMessages(String cid) async {
    final state = _historyState(cid);
    if (state.loadingOlder) return null;
    if (!state.hasMoreOlder) return null;

    final database = db;
    final oldest = _oldestCachedSeq(cid);
    if (oldest <= 0) return null;

    state.loadingOlder = true;
    state.olderError = null;
    notifyListeners();

    String? error;
    try {
      if (database.isOpen) {
        final local = await database.messagesBefore(
          cid,
          beforeSeq: oldest,
          limit: historyPageSize,
        );
        if (database != db) return null;
        if (local.messages.isNotEmpty) {
          _mergeIntoCache(cid, local.messages);
          return null;
        }
      }

      final injected = debugOlderPageLoader;
      if (injected != null) {
        final page = await injected(cid, oldest, historyPageSize);
        if (page == null) return null;
        await _applyOlderPage(cid, page);
        return null;
      }

      final result = await api.messagesPage(cid, limit: historyPageSize, beforeSeq: oldest);
      if (database != db) return null;
      if (!result.ok || result.data == null) {
        if (_serverRejectedPaging(result)) {
          _enterLegacyHistory(cid);
          error = '服务端不支持历史分页';
        } else {
          error = result.message ?? '加载更早的消息失败';
        }
        return error;
      }

      final page = HistoryPage.parse(result.data!);
      if (!page.paged) {
        // 老服务端把 before_seq 也忽略了，返回的是整段历史：收下并收口。
        _enterLegacyHistory(cid);
        await _ingestRows(cid, page.messages, database: database);
        return null;
      }
      await _applyOlderPage(cid, page);
      return null;
    } catch (exception) {
      Diagnostics.add('history.older_error', {'type': exception.runtimeType.toString()});
      error = '加载更早的消息失败';
      return error;
    } finally {
      state.loadingOlder = false;
      state.olderError = error;
      notifyListeners();
    }
  }

  Future<void> _applyOlderPage(String cid, HistoryPage page) async {
    if (page.messages.isNotEmpty) {
      await _ingestRows(cid, page.messages, database: db);
    }
    final state = _historyState(cid);
    // 页空了还说 has_more，再往上滑就会对同一个游标反复请求：
    // 当成到底，宁可少一条也不要打服务端。
    state.hasMoreOlder = page.messages.isEmpty ? false : page.hasMoreOlder;
    state.olderError = null;
    notifyListeners();
  }

  /// 引用跳转的兜底：本机没有这条原消息时，按 seq 向服务端补拉一页。
  ///
  /// 以前只查本地缓存，换设备、清过库或者引用很早以前的发言，就只能看到
  /// 「本机还没有这条原消息」。这里把 seq 当成页尾，取它前面的一小页灌进
  /// 缓存；回来以后页面照常按 seq 定位。
  ///
  /// @returns 取到返回 null，否则是给用户看的提示
  Future<String?> ensureMessageAtSeq(String cid, int seq) async {
    if (seq <= 0) return '这条引用暂时打不开';
    if (messagesOf(cid).any((m) => m.seq == seq)) return null;

    final database = db;
    try {
      final injected = debugQuotedPageLoader;
      final HistoryPage? page;
      if (injected != null) {
        page = await injected(cid, seq + 1, 20);
      } else {
        final result = await api.messagesPage(cid, limit: 20, beforeSeq: seq + 1);
        if (!result.ok || result.data == null) {
          Diagnostics.add('quote.fetch_failed', {'status': result.statusCode ?? 0});
          return result.message ?? '这条引用暂时打不开';
        }
        page = HistoryPage.parse(result.data!);
      }
      if (page == null) return '原消息可能已被删除';
      if (page.messages.isNotEmpty) {
        await _ingestRows(cid, page.messages, database: database);
      }
      if (database != db) return null;
      notifyListeners();
      if (messagesOf(cid).any((m) => m.seq == seq)) return null;
      return '原消息可能已被删除';
    } catch (exception) {
      Diagnostics.add('quote.fetch_error', {'type': exception.runtimeType.toString()});
      return '这条引用暂时打不开';
    }
  }

  // ─── 发消息（SM-11）───────────────────────────────────

  Future<String?> send(String cid, String text, {
    List<int> mentions = const [],
    int? replyTo,
    String? quote,
  }) async {
    final body = text.trim();
    if (body.isEmpty) return null;
    final content = mentions.isEmpty && replyTo == null ? body : jsonEncode({
      'text': body,
      'at': mentions,
      if (replyTo != null) 'reply_to': replyTo,
      if (quote != null) 'quote': quote,
    });

    final clientMsgId = const Uuid().v4();
    final now = DateTime.now().millisecondsSinceEpoch;

    final message = ChatMessage(
      clientMsgId: clientMsgId,
      cid: cid,
      seq: 0,
      fromUid: me!.uid,
      content: content,
      createdAt: now,
      state: MsgState.sending,
    );
    await db.upsertMessage(message);
    _mergeIntoCache(cid, [message]);
    notifyListeners();

    return _trySend(cid, clientMsgId, content, now);
  }

  Future<String?> _trySend(
      String cid, String clientMsgId, String content, int createdAt,
      {int kind = MsgKind.text, bool queueOnTransportError = false}) async {
    final database = db;
    final w = ws;
    if (w == null || w.state != WsState.live) {
      if (queueOnTransportError) return _stickerDeferred;
      // 离线：留在 Failed，等用户点重发或网络恢复
      await db.markFailed(clientMsgId);
      _updateCachedMessage(cid, clientMsgId, (m) => m.copyWith(state: MsgState.failed));
      notifyListeners();
      Diagnostics.add('send.offline');
      return '实时连接未就绪，请联网后重发';
    }

    final r = await w.request(Cmd.send, {
      'client_msg_id': clientMsgId,
      'cid': cid,
      'content': content,
      'kind': kind,
    });
    Diagnostics.add('send.ack', {'code': r['code']});
    if (database != db) return '账号已切换，请重试';
    if (queueOnTransportError && const {5901, 5903, 5904}.contains(r['code'])) {
      return _stickerDeferred;
    }

    if (r['code'] == 0) {
      final d = r['data'] as Map<String, dynamic>?;
      await database.confirmMessage(
        clientMsgId: clientMsgId,
        serverId: d?['msg_id'] as int? ?? 0,
        seq: d?['seq'] as int? ?? 0,
      );
      if (database != db) return '账号已切换，请重试';
      final preview = switch (kind) {
        MsgKind.image => parseStickerMeta(content).isSticker ? '[表情]' : '[图片]',
        MsgKind.file => '[文件]',
        _ => content,
      };
      await _touchConversation(cid, preview, createdAt, d?['seq'] as int? ?? 0);
      if (database != db) return '账号已切换，请重试';
      _updateCachedMessage(
        cid,
        clientMsgId,
        (m) => m.copyWith(
          serverId: d?['msg_id'] as int? ?? 0,
          seq: d?['seq'] as int? ?? 0,
          state: MsgState.sent,
        ),
      );
    } else {
      await db.markFailed(clientMsgId);
      _updateCachedMessage(cid, clientMsgId, (m) => m.copyWith(state: MsgState.failed));
    }

    notifyListeners();
    if (r['code'] == 0) return null;
    final details = r['data'];
    return (details is Map ? details['message'] as String? : null) ??
        (r['message'] as String?) ?? '发送失败';
  }

  Future<void> resend(ChatMessage m) async {
    if (_localSticker(m) != null ||
        (m.kind == MsgKind.image && parseStickerMeta(m.content).isSticker)) {
      await db.upsertMessage(m.copyWith(state: MsgState.queued));
      _updateCachedMessage(m.cid, m.clientMsgId,
          (message) => message.copyWith(state: MsgState.queued));
      notifyListeners();
      unawaited(_flushStickerQueue());
      return;
    }
    await db.upsertMessage(m.copyWith(state: MsgState.sending));
    _updateCachedMessage(m.cid, m.clientMsgId, (message) => message.copyWith(state: MsgState.sending));
    notifyListeners();
    await _trySend(m.cid, m.clientMsgId, m.content, m.createdAt, kind: m.kind);
  }

  // ─── 正在输入（1005）──────────────────────────────────
  //
  // 状态机在 TypingReporter 里（纯逻辑、可单测），这里只做两件事：
  //   1. 把状态交给长连接（不进本地库、不进通知，纯在线信号）；
  //   2. 登出 / 断线这些"页面还没来得及 dispose"的时机替页面收尾 ——
  //      连接一关就再没机会发 false 了。

  /// 当前挂着的「输入中」上报器。同一时刻最多一个聊天页在输入。
  TypingReporter? activeTyping;

  /// 聊天页进页面时把自己挂进来，好让 [logout] / 断线能替它收尾。
  void attachTyping(TypingReporter reporter) {
    activeTyping = reporter;
  }

  /// 聊天页离开时摘掉（只摘自己，别把后来者的顶掉）。
  void detachTyping(TypingReporter reporter) {
    if (identical(activeTyping, reporter)) activeTyping = null;
  }

  /// 上报「正在输入」。只发状态，不上传草稿。
  ///
  /// 返回是否真的把帧写出去了（fire-and-forget，不等 ACK）；
  /// 离线 / 非法 cid 一律 false，调用方不重试。
  bool sendTyping(String cid, bool typing, {int ttlMs = WsClient.typingTtlMs}) {
    if (!isTypingTargetValid(cid)) return false;
    final w = ws;
    if (w == null) return false;
    return w.sendTyping(cid, typing, ttlMs: ttlMs);
  }

  // ─── 收推送 ────────────────────────────────────────────

  Future<void> _onPush(Map<String, dynamic> j) async {
    // 新格式带 cmd，分发到对应处理器
    final cmd = j['cmd'] as int?;
    if (cmd != null) {
      await _dispatchPush(cmd, j);
      return;
    }
    // 兼容老格式（没有 cmd 字段，直接是消息体）
    await _onNewMessage(j);
  }

  Future<void> _dispatchPush(int cmd, Map<String, dynamic> j) async {
    switch (cmd) {
      case Cmd.pushNewMessage:
        await _onNewMessage(j);
      case Cmd.pushReadSync:
        await _onReadSync(j);
      case Cmd.pushRecall:
        await _onRecall(j);
      case Cmd.pushMention:
        // @ 我的消息：直接刷新该会话，让未读和内容可见
        await refreshConversations();
      case Cmd.pushKick:
        await _onKick(j);
      case Cmd.pushFriendReq:
        await refreshFriendRequests();
      case Cmd.pushEvents:
        switch (j['reason']) {
          case 'profile_changed':
          case 'friend_changed':
            await Future.wait([refreshFriends(), refreshConversations(), refreshFriendRequests()]);
          case 'group_profile':
          case 'group_dismissed':
            await refreshConversations();
          default:
            await pullEvents();
        }
      default:
        break;
    }
  }

  /// 服务端把这台设备踢下线。
  ///
  /// 三种来源：同一把密钥在别的设备登录（接管）、管理员强制下线、密钥被收回。
  /// 一律当"登录态没了"处理 —— 不断线只会让人以为还连着。
  Future<void> _onKick(Map<String, dynamic> j) async {
    final reason = j['reason'] as String? ?? '账号已在其他设备登录';
    kickNotice = reason;
    await logout();
    loginError = null;
    notifyListeners();
  }

  /// 已读同步：其他端读了，本端立刻清红点。
  ///
  /// 服务端给的是权威值，直接覆盖本地 —— 不做"取更大值"这类猜测。
  Future<void> _onReadSync(Map<String, dynamic> j) async {
    final cid = j['cid'] as String?;
    final seq = j['last_read_seq'] as int?;
    final database = db;
    if (cid == null || seq == null || !database.isOpen) return;
    final local = await database.conversation(cid);
    if (database != db || local == null || seq < local.lastReadSeq) return;
    await database.updateConversationState(
      cid,
      unread: j['unread'] as int? ?? 0,
      lastReadSeq: seq,
    );
    final updated = await database.conversations();
    if (database != db) return;
    conversations = updated;
    notifyListeners();
  }

  /// 别人撤回了一条消息
  Future<void> _onRecall(Map<String, dynamic> j) async {
    final cid = j['cid'] as String?;
    final msgId = j['msg_id'] as int?;
    if (cid == null || msgId == null) return;
    await db.markRecalled(msgId);
    _updateCachedByServerId(msgId, (message) => message.copyWith(recalled: true));
    notifyListeners();
  }

  /// 拉离线事件，把断线期间错过的好友/会话变更补齐。
  final _eventPulls = <LocalDb, Future<void>>{};
  final _eventPullAgain = <LocalDb>{};
  static const _messageEditedEvent = 7;

  Future<void> pullEvents() {
    final database = db;
    final account = _accountKey;
    if (account == null) return Future.value();
    final pending = _eventPulls[database];
    if (pending != null) {
      _eventPullAgain.add(database);
      return pending;
    }
    return _eventPulls.putIfAbsent(database, () async {
      try {
        do {
          await _pullAccountEvents(database, account);
        } while (_eventPullAgain.remove(database) && database == db);
      } finally {
        _eventPullAgain.remove(database);
        _eventPulls.remove(database);
      }
    });
  }

  Future<void> _pullAccountEvents(LocalDb database, String account) async {
    final prefs = await SharedPreferences.getInstance();
    final cursorKey = 'last_event_id_$account';
    var after = prefs.getInt(cursorKey) ?? 0;
    var refreshSocial = false;
    while (database == db && _accountKey == account) {
      final result = await api.pullEvents(after);
      if (!result.ok || result.data == null || database != db) break;
      final events = (result.data!['events'] as List?) ?? [];
      final cursor = result.data!['next_after_id'] as int? ?? after;
      if (events.isEmpty || cursor <= after) break;
      for (final event in events.whereType<Map>()) {
        if (event['kind'] != _messageEditedEvent) {
          refreshSocial = true;
          continue;
        }
        final payload = event['payload'];
        if (payload is! Map) continue;
        final cid = payload['cid'];
        final id = payload['msg_id'];
        if (cid is! String || id is! int) continue;
        if (database != db) return;
        final latest = await api.getMessage(cid, id);
        if (database != db) return;
        final row = latest.data?['message'];
        if (latest.ok && row is Map<String, dynamic>) {
          await _applyMessageEdit(database, ChatMessage.fromServer(row));
        } else if (latest.statusCode != 403 && latest.statusCode != 404) {
          return;
        }
      }
      if (database != db) return;
      await prefs.setInt(cursorKey, cursor);
      after = cursor;
    }
    if (refreshSocial && database == db) {
      await refreshFriendRequests();
      await refreshGroupInvites();
      await refreshFriends();
      await refreshConversations();
    }
  }

  static const _systemPushChannel = MethodChannel('loom/notifications');
  bool _backgroundReceiverRestored = false;
  Timer? _backgroundRestoreRetry;
  bool backgroundReceiverEnabled = false;
  String backgroundReceiverStatus = '未开启';

  Future<void> setBackgroundReceiverEnabled(bool enabled) async {
    backgroundReceiverEnabled = enabled;
    backgroundReceiverStatus = enabled ? '正在启动' : '未开启';
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('background_receiver_enabled', enabled);
    if (enabled != backgroundReceiverEnabled) return;
    if (!enabled) {
      await _stopBackgroundReceiver();
      return;
    }
    if (systemPushEnabled) await setSystemPushEnabled(false);
    await _startBackgroundReceiver();
  }

  Future<void> _startBackgroundReceiver() async {
    final identity = token;
    if (!Platform.isAndroid || !backgroundReceiverEnabled || identity == null) return;
    var outcome = 'start_failed';
    try {
      outcome = await _systemPushChannel.invokeMethod<String>('startBackgroundReceiver') ??
          'start_failed';
      if (outcome == 'starting') {
        for (var attempt = 0; attempt < 10; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          if (!backgroundReceiverEnabled || token != identity) return;
          final running = await _systemPushChannel.invokeMethod<bool>('backgroundReceiverRunning');
          if (running == true) {
            outcome = 'running';
            break;
          }
        }
      }
    } on PlatformException {
      outcome = 'start_failed';
    } on MissingPluginException {
      outcome = 'start_failed';
    }
    if (!backgroundReceiverEnabled || token != identity) return;
    backgroundReceiverStatus = switch (outcome) {
      'running' => '已启动 · 通知栏保留后台服务状态',
      'permission_denied' => '请先允许 Loom 的系统通知',
      _ => '启动失败 · 请回到 Loom 后重试',
    };
    Diagnostics.add('background_receiver', {'status': outcome});
    notifyListeners();
  }

  Future<void> _stopBackgroundReceiver() async {
    _backgroundRestoreRetry?.cancel();
    _backgroundReceiverRestored = false;
    try {
      await _systemPushChannel.invokeMethod<void>('stopBackgroundReceiver');
    } on PlatformException {
      Diagnostics.add('background_receiver.stop_failed');
    } on MissingPluginException {
      Diagnostics.add('background_receiver.channel_unavailable');
    }
  }

  bool systemPushEnabled = false;
  String systemPushStatus = '未开启';
  bool _systemPushRegistered = false;
  int _systemPushGeneration = 0;
  Future<void>? _systemPushTask;
  DateTime? _lastSystemPushAttempt;
  String? _systemPushResult;

  Future<void> setSystemPushEnabled(bool enabled) async {
    systemPushEnabled = enabled;
    systemPushStatus = enabled ? '正在注册' : '未开启';
    _lastSystemPushAttempt = null;
    _systemPushResult = null;
    final generation = ++_systemPushGeneration;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('system_push_enabled', enabled);
    final pending = _systemPushTask;
    if (pending != null) await pending;
    if (generation != _systemPushGeneration) return;
    if (enabled) {
      await _refreshSystemPush();
    } else {
      await _removeSystemPush();
    }
  }

  Future<void> _removeSystemPush() async {
    _systemPushRegistered = false;
    try {
      await _systemPushChannel.invokeMethod<void>('unregisterSystemPush');
    } on PlatformException {
      // The authenticated deregistration still invalidates server deliveries.
    } on MissingPluginException {
      // The installed APK may lack a vendor SDK.
    }
    if (token != null) await api.unregisterSystemPush();
  }

  Future<void> _refreshSystemPush() async {
    if (!Platform.isAndroid || backgroundReceiverEnabled || !systemPushEnabled ||
        token == null || _accountKey == null) {
      return;
    }
    if (_systemPushResult == 'sdk_unavailable') return;
    final lastAttempt = _lastSystemPushAttempt;
    final retry = _systemPushRegistered ? const Duration(minutes: 5) : const Duration(seconds: 30);
    if (lastAttempt != null && DateTime.now().difference(lastAttempt) < retry) {
      return;
    }
    if (_systemPushTask case final pending?) {
      await pending;
      return;
    }
    _lastSystemPushAttempt = DateTime.now();
    final task = _registerSystemPush(_accountKey!, _systemPushGeneration);
    _systemPushTask = task;
    try {
      await task;
    } finally {
      if (_systemPushTask == task) _systemPushTask = null;
    }
  }

  Future<void> _registerSystemPush(String account, int generation) async {
    bool isCurrent() => systemPushEnabled && account == _accountKey &&
        generation == _systemPushGeneration;
    var status = '未获取到系统推送设备注册';
    var outcome = 'token_pending';
    int? httpStatus;
    try {
      final native = await _systemPushChannel.invokeMapMethod<String, Object?>('registerSystemPush');
      final nativeStatus = native?['status'];
      final provider = native?['provider'];
      final channel = native?['channel'] as String?;
      if (nativeStatus != 'started' || (provider != 'fcm' && provider != 'xiaomi')) {
        outcome = switch (nativeStatus) {
          'permission_denied' => 'permission_denied',
          'app_disabled' => 'app_disabled',
          _ => 'sdk_unavailable',
        };
        status = switch (outcome) {
          'permission_denied' || 'app_disabled' => '请先允许 Loom 的系统通知',
          _ => '此安装包未集成系统推送 SDK',
        };
        return;
      }
      for (var attempt = 0; attempt < 8 && isCurrent(); attempt++) {
        final registration = await _systemPushChannel.invokeMethod<String>('systemPushToken');
        if (registration != null && registration.isNotEmpty && isCurrent()) {
          final result = await api.registerSystemPush(provider as String, registration, account, channel);
          if (!isCurrent()) return;
          _systemPushRegistered = result.ok;
          httpStatus = result.statusCode;
          outcome = result.ok ? 'registered' :
              result.statusCode == 503 ? 'server_not_configured' : 'server_registration_failed';
          status = result.ok
              ? (provider == 'fcm' ? '已注册 FCM 系统推送' : '已注册小米系统推送')
              : result.statusCode == 503 ? '服务器尚未启用系统推送' : '系统推送注册失败';
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 750));
      }
    } on PlatformException {
      status = '系统推送初始化失败';
      outcome = 'native_error';
    } on MissingPluginException {
      status = '此安装包未集成系统推送 SDK';
      outcome = 'sdk_unavailable';
    } finally {
      if (isCurrent()) {
        _systemPushRegistered = outcome == 'registered';
        systemPushStatus = status;
        _systemPushResult = outcome;
        Diagnostics.add('system_push.registration', {
          'registered': _systemPushRegistered,
          'outcome': outcome,
          if (httpStatus != null) 'httpStatus': httpStatus,
        });
        notifyListeners();
      }
    }
  }

  static bool get supportsCloseToTray => Platform.isWindows || Platform.isLinux;
  static const _desktopChannel = MethodChannel('loom/desktop');
  bool closeToTray = false;

  Future<bool> _applyCloseToTray(bool enabled) async {
    try {
      await _desktopChannel.invokeMethod<void>('setCloseToTray', enabled);
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> setCloseToTray(bool enabled) async {
    if (!supportsCloseToTray || !await _applyCloseToTray(enabled)) return false;
    closeToTray = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool('close_to_tray', enabled);
  }

  NotificationPreview notificationPreview = NotificationPreview.notice;

  Future<void> _loadNotificationPreview() async {
    final prefs = await SharedPreferences.getInstance();
    backgroundReceiverEnabled = prefs.getBool('background_receiver_enabled') ?? false;
    if (backgroundReceiverEnabled) backgroundReceiverStatus = '等待登录';
    systemPushEnabled = prefs.getBool('system_push_enabled') ?? false;
    if (systemPushEnabled) systemPushStatus = '等待注册';
    notificationPreview = NotificationPreview.values.firstWhere(
      (mode) => mode.name == prefs.getString('notification_preview'),
      orElse: () => NotificationPreview.notice,
    );
  }

  Future<void> setNotificationPreview(NotificationPreview preview) async {
    notificationPreview = preview;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('notification_preview', preview.name);
  }

  Future<Map<String, Object?>> testMessageNotification() => MessageNotifications.post(
    cid: 'banner-test',
    preview: notificationPreview,
    sender: 'Loom 测试发信者',
    message: '这是一条横幅测试通知',
    test: true,
  );

  Future<void> _notifyMessage(ChatMessage message, {bool catchup = false}) async {
    if (Platform.isAndroid && !backgroundReceiverEnabled && _systemPushRegistered &&
        (catchup || WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused ||
         WidgetsBinding.instance.lifecycleState == AppLifecycleState.hidden)) {
      return; // The vendor posts the background notification for this message.
    }
    if (!MessageNotifications.isSupported) return;
    try {
      final status = await MessageNotifications.post(
        cid: message.cid,
        preview: notificationPreview,
        sender: message.fromName,
        sequence: message.seq,
        account: _accountKey,
        message: switch (message.kind) {
          MsgKind.image => '[图片]',
          MsgKind.file => '[文件]',
          _ => message.displayText,
        },
      );
      Diagnostics.add('notification.result', status);
    } on PlatformException {
      Diagnostics.add('notification.platform_error');
    } on MissingPluginException {
      Diagnostics.add('notification.missing_native_channel');
    }
  }

  Future<void> _onNewMessage(Map<String, dynamic> j) async {
    (LocalDb, String)? processing;
    try {
      final database = db;
      if (!database.isOpen) return;
      final m = ChatMessage.fromServer(j);
      if (m.cid.isEmpty) return;
      final key = (database, m.clientMsgId);
      if (!_processingPushes.add(key)) return;
      processing = key;
      Diagnostics.add('message.push', {'seq': m.seq, 'mine': m.fromUid == me?.uid});

      if (await database.hasMessage(m.clientMsgId) || database != db) return;
      await database.upsertMessage(m);
      if (database != db) return;
      if (_messageCache.containsKey(m.cid)) {
        _mergeIntoCache(m.cid, [m]);
      }
      // Submit the alert before the conversation-list refresh. Only a visible
      // conversation suppresses its own banner.
      if (m.fromUid != me?.uid && _openChats[m.cid]?.call() != true) {
        final conversation = await database.conversation(m.cid);
        if (database != db) return;
        if (conversation?.isMuted != true) {
          unawaited(_notifyMessage(m));
        } else {
          Diagnostics.add('notification.muted');
        }
      }
      await _touchConversation(m.cid, m.content, m.createdAt, m.seq);

      // 别人发来的消息，本地未读 +1；服务端最终会对账
      if (database != db) return;
      if (m.fromUid != me?.uid && _openChats[m.cid]?.call() == true) {
        await markRead(m.cid, throughSeq: m.seq);
      } else if (m.fromUid != me?.uid) {
        final conv = await db.conversation(m.cid);
        if (conv != null) {
          await db.updateConversationState(m.cid, unread: conv.unread + 1);
          conversations = await db.conversations();

        }
      }
      notifyListeners();
    } catch (error) {
      Diagnostics.add('message.push_error', {'type': error.runtimeType.toString()});
    } finally {
      if (processing != null) _processingPushes.remove(processing);
    }
  }

  Future<void> _onAck(Map<String, dynamic> f) async {
    // ack 在 _trySend 里同步处理，这里留空给后续的多端同步
  }

  Future<void> _touchConversation(
      String cid, String text, int time, int seq) async {
    final database = db;
    final uid = me?.uid;
    final c = await database.conversation(cid);
    if (database != db || uid == null) return;
    if (c == null) {
      final peerUid = peerOf(cid, uid);
      if (peerUid == 0) return;
      await database.upsertConversation(Conversation(
        id: cid,
        peerUid: peerUid,
        peerAlias: '',
        peerName: '用户$peerUid',
        lastText: text,
        lastTime: time,
        lastSeq: seq,
      ));
      if (database != db) return;
      await refreshConversations();
      return;
    }
    await database.touchConversation(cid: cid, lastText: text, lastTime: time, lastSeq: seq);
    if (database != db) return;
    final updated = await database.conversations();
    if (database == db) conversations = updated;
  }

  // ─── 外观 ──────────────────────────────────────────────

  Future<void> _loadTheme() async {
    final prefs = await SharedPreferences.getInstance();
    themeMode = switch (prefs.getString('theme_mode')) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  /// 「回车发送消息」开关：默认关，和主题一样落在 shared_preferences。
  Future<void> _loadEnterToSend() async {
    final prefs = await SharedPreferences.getInstance();
    enterToSend = prefs.getBool('enter_to_send') ?? false;
  }

  Future<void> setEnterToSend(bool value) async {
    if (enterToSend == value) return;
    enterToSend = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('enter_to_send', value);
  }

  /// 只给测试用：重新读一遍界面偏好（验证持久化真的写进去了）。
  @visibleForTesting
  Future<void> debugReloadPreferences() async {
    await _loadTheme();
    await _loadEnterToSend();
    await _loadNotificationPreview();
  }

  /// 改主题。写盘失败不影响本次生效——下次启动会退回上一档。
  Future<void> setThemeMode(ThemeMode mode) async {
    if (themeMode == mode) return;
    themeMode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'theme_mode',
      switch (mode) {
        ThemeMode.light => 'light',
        ThemeMode.dark => 'dark',
        ThemeMode.system => 'system',
      },
    );
  }

  // ─── 个人资料 ──────────────────────────────────────────

  /// 上传头像并返回 file_id。复用发图那条上传通道（先查 md5 命中，再真传）。
  Future<String?> uploadAvatar(String path) => uploadForPost(path);

  /// 账号 ID 可用性检查。返回 null 表示可用，否则是给用户看的原因。
  Future<String?> checkCustomId(String value) async {
    final r = await api.checkCustomID(value);
    return r.ok ? null : (r.message ?? '这个账号 ID 不可用');
  }

  /// 保存资料。只传要改的字段，返回 null 表示成功，否则是错误文案。
  Future<String?> saveProfile({
    String? customId,
    String? displayName,
    String? avatar,
    String? bio,
    bool? profilePublic,
  }) async {
    final r = await api.updateProfile(
      customId: customId,
      displayName: displayName,
      avatar: avatar,
      bio: bio,
      profilePublic: profilePublic,
    );
    if (!r.ok) return r.message ?? '保存失败';
    final u = r.data;
    if (u != null) {
      me = Me.fromJson(u);
      await _cacheMe();
      notifyListeners();
    }
    return null;
  }

  Future<void> rename(String name) async {
    final r = await api.rename(name);
    if (r.ok && r.data != null) {
      final profile = Me.fromJson(r.data!);
      await _openAccountCache(profile.uid, profile.alias);
      me = profile;
      await _cacheMe();
      notifyListeners();
    }
  }

  /// 改服务器地址（设置页用）。改完要重新校验。
  Future<void> setServer(String host) async {
    await logout();
    await Config.save(host);
    api.configure();
  }

  @override
  void dispose() {
    _stickerRetry?.cancel();
    _pushSub?.cancel();
    _ackSub?.cancel();
    _wsStateSub?.cancel();
    _reconnectSub?.cancel();
    ws?.dispose();
    super.dispose();
  }
}

/// 登录 token 的落盘位置。
///
/// **现状与取舍**：pubspec 里没有 `flutter_secure_storage`，而本版要求不加新依赖，
/// 所以这里用一条自定义 MethodChannel（`loom/secure`）去够平台安全存储
/// （Android Keystore 加密 / iOS Keychain）。宿主实现了就用；
/// 没实现（桌面端、测试环境、或者还没接原生的包）会抛
/// `MissingPluginException`，这时**明确降级**到 SharedPreferences ——
/// 也就是改造前的老位置，老用户升级后 token 不会丢。
///
/// 降级不是静默的：第一次降级会
///   - `debugPrint` 一条**不含 token 内容**的记录
///   - 在 prefs 里留一个 `secure_token_degraded = true` 标记，方便事后排查
///   - 把原因挂在 [degradedReason] 上
///
/// **日志红线**：任何地方都不要打印 token / Authorization 头。
/// 本文件里没有任何 token 的 print / debugPrint；排障只允许打长度
/// （`token.length`）或"有没有值"，绝不打整串或前后缀。
class _TokenStore {
  _TokenStore._();

  static final _TokenStore instance = _TokenStore._();

  /// 通道名要和宿主（android/ 的 MainActivity）约定一致
  static const _channelName = 'loom/secure';
  static const _channel = MethodChannel(_channelName);

  /// 沿用老 key：降级时就是这条路径，升级无感
  static const _tokenKey = 'token';

  /// 降级标记（只记事实，不记内容）
  static const _degradedFlag = 'secure_token_degraded';

  /// 平台安全存储是否不可用（已降级到明文 prefs）
  static bool degraded = false;

  /// 降级原因，比如 `MissingPluginException` / 具体 PlatformException 的 code
  static String? degradedReason;

  Future<String?> read() async {
    try {
      final v = await _channel.invokeMethod<String>('read', {'key': _tokenKey});
      if (v != null && v.isNotEmpty) return v;
      // 通道能用但没有值：可能之前降级写过，继续往下看 prefs
    } on MissingPluginException {
      await _markDegraded('未注册 $_channelName 通道');
    } on PlatformException catch (e) {
      await _markDegraded(e.code);
    } catch (e) {
      await _markDegraded(e.runtimeType.toString());
    }
    return _readFallback();
  }

  /// 写入 token。返回 true 表示真的进了平台安全存储，false 表示走了降级。
  Future<bool> write(String token) async {
    if (token.isEmpty) return false;
    try {
      await _channel.invokeMethod<void>('write', {'key': _tokenKey, 'value': token});
      // 安全存储写成功就把残留的明文副本清掉，避免两份同时存在
      await _removeFallback();
      return true;
    } on MissingPluginException {
      await _markDegraded('未注册 $_channelName 通道');
    } on PlatformException catch (e) {
      await _markDegraded(e.code);
    } catch (e) {
      await _markDegraded(e.runtimeType.toString());
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenKey, token);
    return false;
  }

  Future<void> delete() async {
    try {
      await _channel.invokeMethod<void>('delete', {'key': _tokenKey});
    } catch (_) {
      // 原生侧删不掉（没通道 / 没实现）也要把降级副本清掉，不能留下登录态
    }
    await _removeFallback();
  }

  Future<String?> _readFallback() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(_tokenKey);
    return (v == null || v.isEmpty) ? null : v;
  }

  Future<void> _removeFallback() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_tokenKey)) await prefs.remove(_tokenKey);
  }

  Future<void> _markDegraded(String reason) async {
    if (!degraded) {
      degraded = true;
      degradedReason = reason;
      // 只记事实，不记凭据：这里永远不要拼接 token
      debugPrint('[cred] 平台安全存储不可用（$degradedReason），token 降级到 SharedPreferences');
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_degradedFlag) != true) {
        await prefs.setBool(_degradedFlag, true);
      }
    } catch (_) {}
  }
}
