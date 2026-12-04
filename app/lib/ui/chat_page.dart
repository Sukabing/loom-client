import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/typing_reporter.dart';
import '../core/chat_image_cache.dart';
import '../data/history.dart';
import '../data/media.dart';
import '../data/models.dart';
import '../data/presence.dart';
import '../data/sticker.dart';
import '../state/app_state.dart';
import 'avatar.dart';
import 'chat_image.dart';
import 'chat_header.dart';
import 'chat_search_page.dart';
import 'composer.dart';
import 'group_settings_page.dart';
import 'sticker_detail_page.dart';
import 'my_chat_status.dart';
import 'sticker_panel.dart';
import 'user_profile_page.dart';

/// 聊天页。
///
/// 注意三处和状态机对应的地方：
///   · 发送中 → 气泡右下角转小圈（SM-11 Sending）
///   · 失败 → 红色感叹号，可点重发（SM-11 Failed）
///   · 消息按 seq 排序，不是按时间（SM-14 的纪律）
class ChatPage extends StatefulWidget {
  final Conversation conversation;
  final String? title;

  const ChatPage({super.key, required this.conversation, this.title});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();

  /// 输入框的焦点节点。
  ///
  /// 以前没有它（Enter 拦截用的是外层 Focus），「正在输入」需要知道
  /// 输入框自己的获焦/失焦，所以显式绑定一个，外加一个监听。
  final _composerFocus = FocusNode(debugLabel: 'composer');

  /// 「正在输入」状态机。节流 / 租约 / 去重都在里面，这里只喂事件。
  late final TypingReporter _typing;

  final _footerKey = GlobalKey();
  bool _sending = false;
  bool _uploading = false;
  final Set<int> _mentions = {};
  ChatMessage? _quote;
  String? _menuMessage;
  int? _historyAnchor;
  bool _quoteJumping = false;
  String? _syncError;
  AppState? _app;
  ({String account, String conversation, String? handle, String text})? _peerDetails;
  int _peerProfileRequest = 0;

  ({String? handle, String text})? get _currentPeerDetails {
    final details = _peerDetails;
    final conv = widget.conversation;
    if (details == null || conv.isGroup || details.conversation != conv.id ||
        details.account != _app?.notificationAccount) {
      return null;
    }
    return (handle: details.handle, text: details.text);
  }
  final _dismissedRecalls = <String>{};

  /// 键盘遮住输入栏时补的高度（0 表示宿主已经处理过）。
  double _keyboardPad = 0;

  bool _atBottom = true;
  bool _followSuspended = false;
  bool _userScrolled = false;
  bool _olderRequestInFlight = false;

  /// 列表顶部那条"加载更早"的槽位高度。
  ///
  /// 固定高度是有意的：加载中/失败/没有更早，槽位高度一变，前插页的
  /// 锚点就会差几个像素，用户看到的那条会轻微跳动。
  static const double _historyHeaderHeight = 34;

  bool _isVisible() => mounted && ModalRoute.of(context)?.isCurrent == true &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) == AppLifecycleState.resumed;

  /// 引用气泡里显示的预览文本。
  ///
  /// 消息内容可能为空、可能是不合法的 UTF-16（旧库搬迁、被截断的 JSON），
  /// `runes.take` 在这些输入上会抛 —— 而它跑在 build 里，一抛整页白屏。
  /// 所以这里全部兜住，宁可显示占位文本。
  String _preview(ChatMessage message) {
    try {
      final content = message.displayText;
      if (content.isEmpty) return '[空消息]';
      return String.fromCharCodes(content.runes.take(100));
    } catch (_) {
      return '[内容不可读]';
    }
  }

  /// 跳到被引用的原消息。
  ///
  /// 原消息可能已被撤回、被清理、或本来就是另一端发的（本机没有）。
  /// 这些都不是崩溃理由：提示一下就好。setState 之后若列表已经变了，
  /// 也不能让异常冒到 build 里。
  Future<void> _openQuotedMessage(int seq) async {
    if (_quoteJumping) return;
    final app = context.read<AppState>();
    try {
      if (!app.messagesOf(widget.conversation.id).any((message) => message.seq == seq)) {
        // 本机没有这条（换过设备、清过库、或者是很早的发言）：
        // 先按 seq 补拉一页，不再直接甩「本机还没有这条原消息」。
        setState(() => _quoteJumping = true);
        final error = await app.ensureMessageAtSeq(widget.conversation.id, seq);
        if (!mounted) return;
        setState(() => _quoteJumping = false);
        if (error != null) {
          showFToast(context: context, title: Text(error));
          return;
        }
      }
      if (!mounted) return;
      setState(() => _historyAnchor = seq);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_scroll.hasClients) _scroll.jumpTo(0);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _quoteJumping = false);
      showFToast(context: context, title: const Text('这条引用暂时打不开'));
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // read 在这里是安全的（listen:false）；dispose 里还要用它发最后一条 false，
    // 所以先把 AppState 抓在手里，别在 dispose 时再摸 context。
    _app = context.read<AppState>();
    _typing = TypingReporter(send: _reportTyping)..bind(widget.conversation.id);
    _app!.attachTyping(_typing);
    _composerFocus.addListener(_onComposerFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _app!.watchOpenChat(widget.conversation.id, _isVisible);
      _refreshPresence();
      unawaited(_refreshPeerStatus());
      _syncMessages();
    });
  }

  /// 页面当前是否还是"用户眼前这一页"（不含前后台判断）。
  ///
  /// 回前台的回调里不能再用 [_isVisible]：那一刻 lifecycleState 可能还是
  /// inactive，会把一次正常的恢复误判成"不可见"。
  bool _routeVisible() => mounted && ModalRoute.of(context)?.isCurrent == true;

  /// 查一次私聊在线状态。群聊、没有 peer uid 的会话直接跳过。
  ///
  /// 节流在 [PeerPresenceController]：同一 uid 30 秒内只发一次，
  /// 所以「打开」和「回前台」都调这里也不会变成轮询。
  void _refreshPresence() {
    final conv = widget.conversation;
    if (conv.isGroup || conv.peerUid <= 0) return;
    unawaited(_app!.presence.refresh(conv.peerUid));
  }

  Future<void> _refreshPeerStatus() async {
    final app = _app!;
    final account = app.notificationAccount;
    final conv = widget.conversation;
    if (account == null || conv.isGroup ||
        (conv.peerUid <= 0 && conv.peerCustomId.isEmpty)) {
      return;
    }
    final request = ++_peerProfileRequest;
    final result = await app.api.userProfile(
      uid: conv.peerUid > 0 ? conv.peerUid : null,
      alias: conv.peerUid > 0 ? null : conv.peerCustomId,
    );
    if (!mounted || request != _peerProfileRequest ||
        widget.conversation.id != conv.id || app.notificationAccount != account) {
      return;
    }
    final data = result.data;
    final profile = result.ok && data != null ? UserProfile.fromJson(data) : null;
    final text = profile?.isPublic == true
        ? profile!.bio.trim().characters.take(10).toString()
        : '';
    final handle = profile?.handle ?? _currentPeerDetails?.handle;
    setState(() => _peerDetails = (
      account: account, conversation: conv.id, handle: handle, text: text,
    ));
  }

  /// 把一条 typing 状态交给长连接。
  ///
  /// 纯在线信号：不落库、不发通知、失败也不提示（状态机自己会去重，
  /// 下一次续期补上）。dispose 里也会走这里，所以只用 [_app]，不碰 context。
  void _reportTyping(String cid, bool typing, int ttlMs) {
    _app?.sendTyping(cid, typing, ttlMs: ttlMs);
  }

  void _onComposerFocusChanged() {
    if (_composerFocus.hasFocus) {
      _typing.focusGained();
    } else {
      _typing.focusLost();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 退到后台 / 切走：对面不该继续看到"在输入"。
    if (state == AppLifecycleState.resumed) {
      _typing.resume();
      // 回到前台且这一页确实在前面时补查一次在线状态（30 秒节流）。
      if (_routeVisible()) {
        _refreshPresence();
        unawaited(_refreshPeerStatus());
      }
    } else {
      _typing.suspend();
    }
  }

  @override
  void didChangeMetrics() {
    // 软键盘弹出/收起、切换输入法、横竖屏都走这里。
    // 位置恢复靠的是重新量一次 footer；只有本来就贴着底部时才跟到最新一条，
    // 正在翻历史时不动 —— 否则键盘一收就把人拽走了。
    final wasAtBottom = _atBottom;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncKeyboardPadding();
      if (wasAtBottom) _jumpToBottom(animate: false);
    });
  }

  Future<void> _syncMessages() async {
    final app = context.read<AppState>();
    final cid = widget.conversation.id;
    String? error;
    try {
      error = await app.loadMessages(cid);
      if (!mounted) return;
      _showLegacyHistoryNotice(app, cid);
      _jumpToBottom();
      if (error == null && _isVisible()) await app.markLoadedMessagesRead(cid);
    } catch (exception) {
      debugPrint('Loom sync failed: ${exception.runtimeType}');
      error = '同步消息失败，请重试';
    }
    if (mounted) setState(() => _syncError = error);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 离开页面必须把「输入中」收干净：先发 false（能发则发），再摘引用。
    // stop() 幂等 —— 已经因为失焦/后台报过 false 就不会重复发。
    _typing.stop();
    _app?.detachTyping(_typing);
    _composerFocus.removeListener(_onComposerFocusChanged);
    _composerFocus.dispose();
    _app?.unwatchOpenChat(widget.conversation.id, _isVisible);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _jumpToBottom({bool animate = true}) {
    if (_historyAnchor != null || !_scroll.hasClients) return;
    final target = _scroll.position.maxScrollExtent;
    if (!animate) {
      if ((_scroll.position.pixels - target).abs() > 0.5) _scroll.jumpTo(target);
      return;
    }
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  /// 服务端不支持分页时给一次非阻塞提示（只一次，不按帧刷）。
  void _showLegacyHistoryNotice(AppState app, String cid) {
    if (!mounted) return;
    if (!app.takeLegacyHistoryNotice(cid)) return;
    showFToast(
      context: context,
      title: const Text('服务端不支持历史分页，已按旧模式加载'),
    );
  }

  /// 补键盘遮挡，但不重复抬高。
  ///
  /// FScaffold 的 footer 是贴着**屏幕底边**画的：键盘弹出时 body 会让出
  /// `viewInsets.bottom`，footer 却不会，于是输入栏正好压在键盘下面。
  /// 这里量 footer 内容的全局底边和键盘顶边的差值：
  ///   · 差值为正 → 还缺这么多，补上；
  ///   · 差值为 0 → 宿主已经消费过键盘（或以后 FScaffold 修好了），一点不加。
  /// 量到的值要加回已经补的部分，否则补上之后差值变 0，下一帧又会撤掉，
  /// 来回抖。
  void _syncKeyboardPadding() {
    if (!mounted) return;
    final box = _footerKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final media = MediaQuery.of(context);
    final inset = media.viewInsets.bottom > media.viewPadding.bottom
        ? media.viewInsets.bottom
        : media.viewPadding.bottom;
    final contentBottom = box.localToGlobal(Offset(0, box.size.height)).dy;
    final keyboardTop = media.size.height - inset;
    final needed =
        (contentBottom - keyboardTop + _keyboardPad).clamp(0.0, inset).toDouble();
    if ((needed - _keyboardPad).abs() > 0.5) {
      setState(() => _keyboardPad = needed);
    }
  }

  /// 每帧之后：量键盘、必要时跟到最后一条。
  ///
  /// `follow` 是 build 时算好的 —— 那时候的滚动位置还是上一帧的，
  /// 才能分辨"用户本来就在底部"还是"用户正在翻历史"。
  void _afterLayout({required bool follow}) {
    if (!mounted) return;
    _syncKeyboardPadding();
    if (follow && !_followSuspended) _jumpToBottom(animate: false);
    _followSuspended = false;
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final metrics = notification.metrics;
    _atBottom = (metrics.maxScrollExtent - metrics.pixels) <= 120;
    if (notification is UserScrollNotification) {
      _userScrolled = notification.direction == ScrollDirection.forward;
    }
    final dragTowardHistory = notification is ScrollUpdateNotification &&
        notification.dragDetails != null &&
        (notification.scrollDelta ?? 0) < 0;
    final dragPastTop = notification is OverscrollNotification &&
        notification.dragDetails != null &&
        notification.overscroll < 0;
    if (metrics.pixels <= metrics.minScrollExtent + 160 &&
        (dragTowardHistory || dragPastTop ||
            (_userScrolled && (notification is ScrollUpdateNotification ||
                notification is UserScrollNotification)))) {
      unawaited(_loadOlder());
    }
    if (notification is ScrollEndNotification) _userScrolled = false;
    return false;
  }

  /// 加载更早一页，并保持用户当前看到的那条不跳。
  Future<void> _loadOlder() async {
    if (_historyAnchor != null || _olderRequestInFlight) return;
    final app = context.read<AppState>();
    final cid = widget.conversation.id;
    if (!app.hasOlderMessages(cid) || app.olderMessagesLoading(cid)) return;

    final oldMax = _scroll.hasClients ? _scroll.position.maxScrollExtent : 0.0;
    _olderRequestInFlight = true;
    _followSuspended = true;
    String? error;
    try {
      error = await app.loadOlderMessages(cid);
    } catch (exception) {
      debugPrint('Loom older history failed: ${exception.runtimeType}');
      error = '加载更早的消息失败';
    } finally {
      _olderRequestInFlight = false;
    }
    if (!mounted) return;
    // 数据已经进来、马上就要重建这一帧：无论如何别再跟到底部。
    _followSuspended = true;
    _showLegacyHistoryNotice(app, cid);
    if (error != null) return;

    final oldPixels = _scroll.hasClients ? _scroll.position.pixels : 0.0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _preserveHistoryAnchor(oldPixels: oldPixels, oldMaxExtent: oldMax);
    });
  }

  /// 顶部插入后把视口钉在原来的内容上。
  ///
  /// 为什么校正两次：`maxScrollExtent` 在列表里还有没构建的条目时可能是
  /// **估算值**（SliverList 用已构建条目的平均高度外推）。前插一页之后，
  /// 第一帧拿到的增长量会差几个像素，等下一帧真实高度结算完再校一次，
  /// 用户看到的那条才真的不动。第二次只在偏差很小时才纠 —— 万一用户
  /// 在这两帧里自己滑走了，不许把人拽回来。
  void _preserveHistoryAnchor({
    required double oldPixels,
    required double oldMaxExtent,
    int passes = 2,
  }) {
    if (!mounted || passes <= 0 || !_scroll.hasClients) return;
    final position = _scroll.position;
    final target = scrollOffsetAfterPrepend(
      pixels: oldPixels,
      oldMaxExtent: oldMaxExtent,
      newMaxExtent: position.maxScrollExtent,
    );
    final delta = (position.pixels - target).abs();
    if (delta > 0.5 && (passes == 2 || delta < 60)) position.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _preserveHistoryAnchor(
        oldPixels: oldPixels,
        oldMaxExtent: oldMaxExtent,
        passes: passes - 1,
      );
    });
  }

  /// 列表顶部固定高度的一条：加载中 / 可重试 / 没有更早。
  Widget _historyHeader({
    required bool loading,
    required bool hasMore,
    required String? error,
  }) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    final Widget child;
    if (error != null && hasMore) {
      child = GestureDetector(
        onTap: _loadOlder,
        behavior: HitTestBehavior.opaque,
        child: Text(
          '加载更早的消息失败，点此重试',
          style: style.xs.copyWith(color: colors.primary),
        ),
      );
    } else if (loading) {
      child = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (hasMore) {
      child = GestureDetector(
        onTap: _loadOlder,
        behavior: HitTestBehavior.opaque,
        child: Text(
          '上滑或点击加载更早的消息',
          style: style.xs.copyWith(color: colors.primary),
        ),
      );
    } else {
      child = Text(
        '没有更早的消息了',
        style: style.xs.copyWith(color: colors.mutedForeground),
      );
    }
    return SizedBox(
      height: _historyHeaderHeight,
      child: Center(child: child),
    );
  }

  /// 实体键盘 Enter：开启「回车发送」后发送，Shift+Enter 换行，
  /// 输入法组合/选词时一律交还给输入法。
  KeyEventResult _handleComposerKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    final app = context.read<AppState>();
    final action = decideComposerEnter(
      enterToSend: app.enterToSend,
      text: _input.text,
      shiftPressed: HardwareKeyboard.instance.isShiftPressed,
      composing: _input.value.composing.isValid,
      busy: _sending || _uploading,
    );
    if (action != ComposerEnterAction.send) return KeyEventResult.ignored;
    _send();
    return KeyEventResult.handled;
  }

  /// 附件：图片 / 文件。语音留到后面（要麦克风权限和录音插件）。
  Future<void> _showAttachSheet() async {
    final app = context.read<AppState>();
    final cid = widget.conversation.id;

    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: const Text('相册'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('拍照'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: const Text('文件'),
              onTap: () => Navigator.pop(ctx, 'file'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;

    String? path;
    if (action == 'gallery') {
      path = (await Media.pickImage())?.path;
    } else if (action == 'camera') {
      path = (await Media.takePhoto())?.path;
    } else {
      final r = await FilePicker.platform.pickFiles(withReadStream: false);
      path = r?.files.single.path;
    }
    if (path == null || !mounted) return;

    setState(() => _uploading = true);
    final err = action == 'file'
        ? await app.sendFile(cid, path)
        : await app.sendImage(cid, path);
    if (!mounted) return;
    setState(() => _uploading = false);

    if (err != null) {
      showFToast(
        context: context,
        title: const Text('上传失败'),
        description: Text(err),
        icon: const Icon(Icons.error_outline),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
  }

  /// 打开表情面板（底部弹出）。点表情立即发送。
  Future<void> _showStickerPanel() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.5,
          child: StickerPanel(onPick: _sendPickedSticker),
        ),
      ),
    );
  }

  Future<void> _sendPickedSticker(Sticker sticker) async {
    if (!mounted) return;
    final app = context.read<AppState>();
    final lib = app.stickerLibrary;
    if (lib == null) return;
    final file = await lib.fileFor(sticker);
    final exists = await file.exists();
    if (!mounted) return;
    if (!exists) {
      showFToast(context: context, title: const Text('表情文件不存在'));
      return;
    }
    final err = await app.sendSticker(
      widget.conversation.id,
      file.path,
      meta: StickerMeta(isSticker: true, name: sticker.name, desc: sticker.desc),
    );
    if (!mounted) return;
    if (err != null) {
      showFToast(
        context: context,
        title: const Text('发送失败'),
        description: Text(err),
        icon: const Icon(Icons.error_outline),
      );
    } else if (!app.online) {
      showFToast(context: context, title: const Text('表情已排队，连接恢复后自动发送'));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
  }

  void _addMention(int uid, String name) {
    if (!_mentions.add(uid)) return;
    final text = '${_input.text}@$name ';
    _input.value = TextEditingValue(
      text: text, selection: TextSelection.collapsed(offset: text.length),
    );
  }

  Future<void> _pickMention() async {
    final app = context.read<AppState>();
    final result = await app.api.groupMembers(widget.conversation.peerUid);
    if (!mounted) return;
    if (!result.ok) {
      showFToast(context: context, title: Text(result.message ?? '无法读取群成员'));
      return;
    }
    final members = ((result.data?['members'] as List?) ?? const [])
        .map((item) => GroupMember.fromJson(item as Map<String, dynamic>))
        .where((member) => member.uid != app.me?.uid && member.status == 0)
        .toList();
    final member = await showModalBottomSheet<GroupMember>(
      context: context,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('@ 群成员')),
            if (members.isEmpty) const ListTile(title: Text('没有可提醒的成员')),
            for (final member in members)
              ListTile(
                title: Text(member.name.isNotEmpty
                    ? member.name
                    : (member.customId.isNotEmpty ? '@${member.customId}' : '请先设置账号 ID')),
                subtitle: member.customId.isEmpty ? null : Text('@${member.customId}'),
                onTap: () => Navigator.pop(sheet, member),
              ),
          ],
        ),
      ),
    );
    if (!mounted || member == null) return;
    _addMention(member.uid,
        member.name.isNotEmpty
            ? member.name
            : (member.customId.isNotEmpty ? '@${member.customId}' : '请先设置账号 ID'));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;

    setState(() => _sending = true);
    _input.clear();
    final mentions = _mentions.toList();
    _mentions.clear();
    final quote = _quote;
    setState(() {
      _quote = null;
      _historyAnchor = null;
    });
    try {
      final error = await context.read<AppState>().send(
        widget.conversation.id,
        text,
        mentions: mentions,
        replyTo: quote?.seq,
        quote: quote == null ? null : _preview(quote),
      );
      if (mounted && error != null) showFToast(context: context, title: Text(error));
    } catch (exception) {
      debugPrint('Loom send failed: ${exception.runtimeType}');
      if (mounted) showFToast(context: context, title: const Text('发送失败，请重试'));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
  }

  /// 长按消息的菜单。
  ///
  /// 以前是 `showModalBottomSheet` —— 整个下半屏被顶起来，感觉像"换了一页"。
  /// 在长按位置显示操作菜单。这里用 `showMenu`：
  /// 它按长按的坐标定位，点外面就关，不打断阅读位置。
  Future<void> _openSearch(AppState app) async {
    final seq = await Navigator.of(context).push<int>(
      MaterialPageRoute(builder: (_) => ChatSearchPage(api: app.api, cid: widget.conversation.id)),
    );
    if (mounted && seq != null) await _openQuotedMessage(seq);
  }

  Future<void> _editSentMessage(AppState app, ChatMessage message) async {
    var draft = message.displayText;
    String? error;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) => PopScope(
          canPop: !saving,
          child: AlertDialog(
            title: const Text('编辑消息'),
            content: TextFormField(
              initialValue: draft,
              autofocus: true,
              maxLines: 6,
              minLines: 2,
              enabled: !saving,
              onChanged: (text) => draft = text,
              decoration: InputDecoration(errorText: error),
            ),
            actions: [
              TextButton(onPressed: saving ? null : () => Navigator.pop(context), child: const Text('取消')),
              FilledButton(
                onPressed: saving ? null : () async {
                  final text = draft.trim();
                  if (text.isEmpty) {
                    refresh(() => error = '请输入消息内容');
                    return;
                  }
                  if (text == message.displayText.trim()) {
                    Navigator.pop(context);
                    return;
                  }
                  refresh(() { saving = true; error = null; });
                  final String? failure;
                  try {
                    failure = await app.editMessage(message, text);
                  } catch (_) {
                    if (!context.mounted) return;
                    refresh(() { saving = false; error = '编辑失败，请重试'; });
                    return;
                  }
                  if (!context.mounted) return;
                  if (failure == null) {
                    Navigator.pop(context);
                  } else {
                    refresh(() { saving = false; error = failure; });
                  }
                },
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showMessageMenu(
    AppState app,
    ChatMessage m,
    Offset globalPosition,
  ) async {
    if (m.recalled || _menuMessage != null) return;
    final mine = m.fromUid == app.me?.uid;
    final canRecall = m.serverId != null &&
        (mine || widget.conversation.canRecallOthers);
    final canEdit = mine && m.kind == MsgKind.text && m.serverId != null && m.state == MsgState.sent;
    final canCopy = m.kind == MsgKind.text && m.displayText.trim().isNotEmpty;
    final canMention = widget.conversation.isGroup && !mine && m.fromUid > 0;
    final canDownload = m.state == MsgState.sent && m.fileId != null;

    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.of(context).size;
    final items = <PopupMenuEntry<String>>[
      if (m.serverId != null && m.seq > 0)
        const PopupMenuItem(value: 'quote', child: Text('引用')),
      if (canMention)
        const PopupMenuItem(value: 'mention', child: Text('@ 这位成员')),
      if (canDownload)
        const PopupMenuItem(value: 'download', child: Text('另存为…')),
      if (canCopy)
        const PopupMenuItem(
          value: 'copy',
          height: 42,
          child: Row(
            children: [
              Icon(Icons.copy_rounded, size: 17),
              SizedBox(width: 10),
              Text('复制'),
            ],
          ),
        ),
      if (canEdit)
        const PopupMenuItem(value: 'edit', child: Text('编辑消息')),
      if (canRecall)
        PopupMenuItem(
          value: 'recall',
          height: 42,
          child: Row(
            children: [
              const Icon(Icons.undo_rounded, size: 17),
              const SizedBox(width: 10),
              Text(mine ? '撤回' : '撤回（管理员）'),
            ],
          ),
        ),
    ];
    if (items.isEmpty) return;

    setState(() => _menuMessage = m.clientMsgId);
    String? picked;
    try {
      picked = await showMenu<String>(
        context: context,
        requestFocus: false,
        position: RelativeRect.fromRect(
          globalPosition & Size.zero, Offset.zero & size,
        ),
        items: items,
      );
    } finally {
      if (mounted) setState(() => _menuMessage = null);
    }
    if (picked == null || !mounted) return;

    if (picked == 'edit') {
      await _editSentMessage(app, m);
      return;
    }
    if (picked == 'quote') {
      setState(() => _quote = m);
      return;
    }
    if (picked == 'mention') {
      _addMention(m.fromUid, m.fromName.isEmpty ? '用户 ${m.fromUid}' : m.fromName);
      return;
    }
    if (picked == 'download') {
      try {
        final bytes = await app.api.downloadFile(m.fileId!);
        if (bytes == null) throw StateError('下载失败');
        if (!mounted) return;
        final name = (_parseMeta(m.content)['name'] as String?) ?? '附件';
        final path = await FilePicker.platform.saveFile(
          fileName: name.split(RegExp(r'[/\\]')).last,
          bytes: Uint8List.fromList(bytes),
        );
        if (path != null && (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
          await File(path).writeAsBytes(bytes);
        }
      } catch (_) {
        if (mounted) showFToast(context: context, title: const Text('附件保存失败'));
      }
      return;
    }
    if (picked == 'copy') {
      await Clipboard.setData(ClipboardData(text: m.displayText));
      if (!mounted) return;
      showFToast(
        context: context,
        title: const Text('已复制'),
        icon: const Icon(Icons.check_circle_outline),
      );
      return;
    }

    final done = await app.recall(widget.conversation.id, m);
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(done ? '已撤回' : '撤回失败（可能超过 2 分钟）'),
      icon: Icon(done ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  /// 标题下面那行小字：单聊显示对方账号 ID，群聊显示群短码（没有就退回群号）。
  String get _subtitle {
    final c = widget.conversation;
    if (c.isGroup) {
      if (c.groupAlias.isNotEmpty) return '短码 ${c.groupAlias}';
      if (c.groupNo.isNotEmpty) return '群号 ${c.groupNo}';
      return '';
    }
    final handle = _currentPeerDetails?.handle ?? c.peerCustomId;
    return handle.isNotEmpty ? '@$handle' : '请先设置账号 ID';
  }

  /// 点头名字进二级页：单聊去对方资料，群聊去群设置。
  Future<void> _openSecondaryPage() async {
    final app = context.read<AppState>();
    final conv = widget.conversation;
    if (conv.isGroup) {
      await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => GroupSettingsPage(conversation: conv)),
      );
      if (!mounted) return;
      await app.refreshConversations();
      return;
    }
    // 单聊：peerUid 就是对方。没有 uid（理论上不会）就退回按别名解析。
    if (conv.peerUid <= 0) {
      if (conv.peerCustomId.isEmpty) return;
      final conv2 = await app.openByAlias(conv.peerCustomId);
      if (!mounted || conv2 == null) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => UserProfilePage(uid: conv2.peerUid, fallbackName: conv2.peerName),
        ),
      );
      if (mounted) await _refreshPeerStatus();
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => UserProfilePage(uid: conv.peerUid, fallbackName: conv.peerName),
      ),
    );
    if (mounted) await _refreshPeerStatus();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final me = app.me;
    final messages = app.messagesOf(widget.conversation.id);
    final from = _historyAnchor == null ? -1 : messages.indexWhere((m) => m.seq == _historyAnchor);
    final msgs = (from < 0 ? messages : messages.sublist(from))
        .where((m) => !m.recalled || !_dismissedRecalls.contains(m.clientMsgId)).toList();
    final colors = context.theme.colors;
    final desktop = switch (Theme.of(context).platform) {
      TargetPlatform.linux || TargetPlatform.windows || TargetPlatform.macOS => true,
      _ => false,
    };

    // 分页状态。只有没在看引用跳转时才有"加载更早"这一条。
    final showOlderHeader = _historyAnchor == null && msgs.isNotEmpty;
    final hasOlder = app.hasOlderMessages(widget.conversation.id);
    final olderError = app.olderMessagesError(widget.conversation.id);
    final olderLoading = app.olderMessagesLoading(widget.conversation.id);

    // 用上一帧的位置判断"是不是贴在底部"：新消息只在本来就在底部时跟随，
    // 正在翻历史时不许被拽走。
    final follow = _atBottom && _historyAnchor == null && !_followSuspended;
    WidgetsBinding.instance.addPostFrameCallback((_) => _afterLayout(follow: follow));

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
            onPress: () => _openSearch(app),
            child: const Tooltip(message: '搜索聊天', child: Icon(Icons.search)),
          ),
          if (widget.conversation.isGroup)
                FButton.icon(
                  onPress: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => GroupSettingsPage(conversation: widget.conversation),
                      ),
                    );
                    if (!context.mounted) return;
                    await app.refreshConversations();
                  },
                  child: const Icon(Icons.more_horiz),
                ),
        ],
        title: ListenableBuilder(
          listenable: app.presence,
          builder: (context, _) {
            // 只有单聊显示在线状态；群聊的 peerUid 是群 id，查了也没有意义。
            final presence = widget.conversation.isGroup || widget.conversation.peerUid <= 0
                ? null
                : app.presence
                        .snapshotFor(widget.conversation.peerUid)
                        ?.presence ??
                    PeerPresence.unknown;
            return ChatHeaderTitle(
              // 点头名字进二级页：单聊 → 对方资料，群聊 → 群设置。
              title: widget.title ?? widget.conversation.peerName,
              // 单聊下面挂对方短码，群聊下面挂群短码 —— 同一个位置，一样的作用：
              // 让人一眼看到"这个会话对外的 id 是什么"，配置插件时直接抄。
              subtitle: _subtitle,
              chatStatus: _currentPeerDetails?.text ?? '',
              presence: presence,
              onTap: _openSecondaryPage,
            );
          },
        ),
      ),
      footer: Padding(
        // 只在键盘确实压住输入栏时才补，避免和宿主已有的 resize 叠加。
        padding: EdgeInsets.only(bottom: _keyboardPad),
        child: Container(
          key: _footerKey,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: colors.border)),
          ),
          child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (app.notificationAccount case final account?)
              MyChatStatus(
                key: ValueKey(account),
                account: account,
                id: app.me?.customId.isNotEmpty == true ? app.me!.customId : null,
              ),
            if (app.loggedIn && !app.online)
              Row(
                children: [
                  Expanded(child: Text(app.conn == ConnState.connecting
                      ? '正在连接服务器…' : '实时连接未就绪')),
                  if (app.conn != ConnState.connecting)
                    TextButton(onPressed: app.refreshAfterResume, child: const Text('重连')),
                ],
              ),
            if (_syncError case final error?)
              Row(
                children: [
                  Expanded(child: Text(error)),
                  TextButton(onPressed: _syncMessages, child: const Text('重试')),
                ],
              ),
            // 引用条和「回到最新消息」都带 InkWell，必须有 Material 祖先，
            // 否则 build 阶段抛 `Null check operator used on a null value`
            // （Material.of）—— 就是「点引用之后整页白掉」的那条栈。
            if (_historyAnchor != null || _quote != null)
              Material(
                type: MaterialType.transparency,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_historyAnchor != null)
                      TextButton(
                        onPressed: () => setState(() => _historyAnchor = null),
                        child: const Text('回到最新消息'),
                      ),
                    if (_quote case final quote?)
                      ListTile(
                        dense: true,
                        title: Text(_preview(quote), maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: IconButton(
                          tooltip: '取消引用',
                          onPressed: () => setState(() => _quote = null),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                  ],
                ),
              ),
            Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  FButton.icon(
                    onPress: _showAttachSheet,
                    child: const Icon(Icons.add_circle_outline),
                  ),
                  FButton.icon(
                    onPress: _showStickerPanel,
                    child: const Icon(Icons.sentiment_satisfied_alt_outlined),
                  ),
                  if (widget.conversation.isGroup)
                    IconButton(
                      tooltip: '@ 群成员',
                      icon: const Icon(Icons.alternate_email),
                      onPressed: _pickMention,
                    ),
                  const SizedBox(width: 6),
                  Expanded(
                    // Focus 只拦实体键盘的 Enter：软键盘仍然走
                    // TextInputAction.newline，多行编辑和发送按钮都不变。
                    child: Focus(
                      onKeyEvent: (node, event) => _handleComposerKey(event),
                      child: TextField(
                        controller: _input,
                        focusNode: _composerFocus,
                        // 输入 / 粘贴 / 编辑都走这里续期。节流和租约由
                        // TypingReporter 管，所以这里可以放心每键都喊一次。
                        onChanged: (_) => _typing.onEdit(),
                        minLines: 1,
                        maxLines: 5,
                        textInputAction: TextInputAction.newline,
                        decoration: InputDecoration(
                          hintText: '说点什么…',
                          filled: true,
                          fillColor: colors.secondary,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide.none,
                          ),
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FButton.icon(
                    onPress: _sending ? null : () { _send(); },
                    child: const Icon(Icons.send_rounded),
                  ),
                ],
            ),
          ],
        ),
      ),
      ),
      child: Stack(
        children: [
          msgs.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.chat_bubble_outline_rounded,
                      size: 36, color: colors.mutedForeground),
                  const SizedBox(height: 10),
                  Text(
                    '还没有消息，打个招呼吧',
                    style: context.theme.typography.sm
                        .copyWith(color: colors.mutedForeground),
                  ),
                ],
              ),
            )
          : NotificationListener<ScrollNotification>(
              onNotification: _onScrollNotification,
              child: ListView.builder(
              controller: _scroll,
              // 视口外多预备一屏，滚动时图片先起步加载，减少空白。
              cacheExtent: 600,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              itemCount: msgs.length + (showOlderHeader ? 1 : 0),
              itemBuilder: (ctx, i) {
                if (showOlderHeader && i == 0) {
                  return _historyHeader(
                    loading: olderLoading,
                    hasMore: hasOlder,
                    error: olderError,
                  );
                }
                final index = showOlderHeader ? i - 1 : i;
                final m = msgs[index];
                final mine = m.fromUid == me?.uid;
                final meta = m.kind == MsgKind.text && !m.recalled ? _parseMeta(m.content) : const <String, dynamic>{};
                final replyTo = meta['reply_to'];
                final showTime = index == 0 ||
                    m.createdAt - msgs[index - 1].createdAt > 5 * 60 * 1000;

                return Column(
                  children: [
                    if (showTime) _TimeDivider(ms: m.createdAt),
                    if (replyTo is int && replyTo > 0)
                      Align(
                        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                        child: TextButton(
                          onPressed: () => _openQuotedMessage(replyTo),
                          child: Text(
                            '引用：${meta['quote'] is String ? meta['quote'] : '查看原消息'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    GestureDetector(
                      onTap: m.recalled
                          ? () => setState(() => _dismissedRecalls.add(m.clientMsgId))
                          : null,
                      onSecondaryTapUp: desktop
                          ? (d) => _showMessageMenu(app, m, d.globalPosition)
                          : null,
                      onLongPressStart: desktop
                          ? null
                          : (d) => _showMessageMenu(app, m, d.globalPosition),
                      child: _Bubble(
                        message: m,
                        mine: mine,
                        selected: _menuMessage == m.clientMsgId,
                        // 群聊里才显示发送者；单聊看气泡左右就知道是谁
                        showSender: widget.conversation.isGroup && !mine,
                        onRetry: () => app.resend(m),
                        token: app.token,
                        deviceId: app.device?.deviceId ?? '',
                      ),
                    ),
                  ],
                );
              },
            ),
            ),
          if (_uploading)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black26,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surface,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text('上传中…'),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TimeDivider extends StatelessWidget {
  final int ms;

  const _TimeDivider({required this.ms});

  @override
  Widget build(BuildContext context) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final sameDay =
        d.year == now.year && d.month == now.month && d.day == now.day;
    final label = sameDay
        ? '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}'
        : '${d.month}/${d.day} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Text(
        label,
        style: context.theme.typography.xs
            .copyWith(color: context.theme.colors.mutedForeground),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  final ChatMessage message;
  final bool mine;
  final bool selected;

  /// 群聊里别人的消息：左侧画出头像，气泡上方标出发言人。
  final bool showSender;
  final VoidCallback onRetry;
  final String? token;
  final String deviceId;

  const _Bubble({
    required this.message,
    required this.mine,
    required this.selected,
    required this.onRetry,
    this.showSender = false,
    this.token,
    this.deviceId = '',
  });

  @override
  Widget build(BuildContext context) {
    final failed = message.state == MsgState.failed;
    final sending = message.state == MsgState.sending;

    if (message.recalled) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Text(
            mine ? '你撤回了一条消息' : '对方撤回了一条消息',
            style: context.theme.typography.xs
                .copyWith(color: context.theme.colors.mutedForeground),
          ),
        ),
      );
    }

    final Widget bubble;
    switch (message.kind) {
      case MsgKind.image when message.fileId == null &&
          (message.state == MsgState.queued || message.state == MsgState.failed):
        bubble = Padding(
          padding: const EdgeInsets.all(8),
          child: Text(message.state == MsgState.queued ? '表情待发送' : '表情发送失败'),
        );
      case MsgKind.image:
        bubble = _ImageBubble(message: message, mine: mine);
      case MsgKind.file:
        bubble = _FileBubble(message: message, mine: mine, token: token, deviceId: deviceId);
      default:
        bubble = _TextBubble(message: message, mine: mine);
    }

    // 群聊：头像独立一列，顶到气泡上方；名字只在气泡第一行出现一次。
    final senderName =
        message.fromName.isNotEmpty ? message.fromName : '用户 ${message.fromUid}';

    final avatar = showSender
        ? Padding(
            padding: const EdgeInsets.only(right: 8, top: 2),
            child: UserAvatar(
              size: 32,
              name: senderName,
              fileId: message.fromAvatar,
            ),
          )
        : null;

    final displayedBubble = selected
        ? ColorFiltered(
            key: const ValueKey('selected-message'),
            colorFilter: const ColorFilter.mode(Colors.black26, BlendMode.srcATop),
            child: bubble,
          )
        : bubble;
    final body = showSender
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 3, left: 2),
                child: Text(
                  senderName,
                  style: context.theme.typography.xs
                      .copyWith(color: context.theme.colors.mutedForeground),
                ),
              ),
              displayedBubble,
            ],
          )
        : displayedBubble;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (avatar != null) avatar,
          if (mine && message.state == MsgState.queued)
            const Padding(
              padding: EdgeInsets.all(4),
              child: Tooltip(message: '等待发送', child: Icon(Icons.schedule, size: 16)),
            ),
          if (mine && (sending || failed)) ...[
            failed
                ? InkWell(
                    onTap: onRetry,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.error_outline,
                          size: 16, color: Colors.red),
                    ),
                  )
                : const Padding(
                    padding: EdgeInsets.all(4),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    ),
                  ),
            const SizedBox(width: 4),
          ],
          if (avatar != null) Flexible(child: body) else body,
        ],
      ),
    );
  }
}


class _TextBubble extends StatelessWidget {
  final ChatMessage message;
  final bool mine;
  const _TextBubble({required this.message, required this.mine});

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.72),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: mine ? colors.primary : colors.secondary,
        borderRadius: BorderRadius.only(
          topLeft: const Radius.circular(14),
          topRight: const Radius.circular(14),
          bottomLeft: Radius.circular(mine ? 14 : 4),
          bottomRight: Radius.circular(mine ? 4 : 14),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message.displayText,
            style: context.theme.typography.sm.copyWith(
              color: mine ? colors.primaryForeground : colors.secondaryForeground,
              height: 1.45,
            ),
          ),
          if (message.editedAt > 0)
            Text('已编辑', style: context.theme.typography.xs.copyWith(
              color: (mine ? colors.primaryForeground : colors.secondaryForeground).withValues(alpha: .72),
            )),
        ],
      ),
    );
  }
}

/// 图片气泡：缩略图先按宽高占位，点开进大图；加载/失败/已清理都在原位。
class _ImageBubble extends StatelessWidget {
  final ChatMessage message;
  final bool mine;

  const _ImageBubble({required this.message, required this.mine});

  @override
  Widget build(BuildContext context) {
    final fileId = message.fileId;
    if (fileId == null || fileId.isEmpty) {
      return _TextBubble(
        message: const ChatMessage(
          clientMsgId: '',
          cid: '',
          seq: 0,
          fromUid: 0,
          content: '[图片]',
          createdAt: 0,
          state: MsgState.sent,
        ),
        mine: mine,
      );
    }

    final meta = _parseMeta(message.content);
    final width = (meta['width'] as num?)?.toInt() ?? 0;
    final height = (meta['height'] as num?)?.toInt() ?? 0;
    final caption = (meta['text'] as String?)?.trim() ?? '';

    // 表情：紧凑小图，点开进大图说明页（不放大、不另存为）。
    final stickerMeta = parseStickerMeta(message.content);
    if (stickerMeta.isSticker) {
      return _StickerBubble(
        fileId: fileId,
        peerMeta: stickerMeta,
        mine: mine,
        sent: message.state == MsgState.sent,
      );
    }

    return ChatImageView(
      fileId: fileId,
      width: width,
      height: height,
      caption: message.recalled ? '' : caption,
      mine: mine,
      sent: message.state == MsgState.sent,
    );
  }
}

/// 表情气泡：固定紧凑尺寸（最长边约 140px），点开进大图说明页。
class _StickerBubble extends StatefulWidget {
  final String fileId;
  final StickerMeta peerMeta;
  final bool mine;
  final bool sent;

  const _StickerBubble({
    required this.fileId,
    required this.peerMeta,
    required this.mine,
    required this.sent,
  });

  @override
  State<_StickerBubble> createState() => _StickerBubbleState();
}

class _StickerBubbleState extends State<_StickerBubble> {
  static const double _edge = 140;
  Future<ChatImageResult>? _future;
  int? _accountId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _StickerBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fileId != widget.fileId) _load();
  }

  void _load() {
    final app = context.read<AppState>();
    _accountId = app.me?.uid ?? 0;
    _future = ChatImageCache.instance.load(
      app.api,
      widget.fileId,
      accountId: _accountId!,
      token: app.token,
    );
  }

  void _open(ChatImageResult result) {
    if (result.file == null) return;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => StickerDetailPage(
          fileId: widget.fileId,
          peerMeta: widget.peerMeta,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accountId = context.select<AppState, int>((s) => s.me?.uid ?? 0);
    if (accountId != _accountId) _load();

    return FutureBuilder<ChatImageResult>(
      future: _future,
      builder: (context, snapshot) {
        final result = snapshot.data;
        final loading = snapshot.connectionState != ConnectionState.done;
        final Widget image;
        if (loading) {
          image = _placeholder();
        } else if (result == null || !result.ok) {
          image = _failed();
        } else {
          image = ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: GestureDetector(
              onTap: () => _open(result),
              child: Image.file(
                result.file!,
                width: _edge,
                height: _edge,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => _failed(),
              ),
            ),
          );
        }

        return Stack(
          children: [
            image,
            if (!widget.sent)
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(
                    child: widget.mine
                        ? const Icon(Icons.schedule_send_outlined,
                            color: Colors.white, size: 18)
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _placeholder() => Container(
        width: _edge,
        height: _edge,
        decoration: BoxDecoration(
          color: context.theme.colors.secondary,
          borderRadius: BorderRadius.circular(10),
        ),
        alignment: Alignment.center,
        child: const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );

  Widget _failed() => Container(
        width: _edge,
        height: _edge,
        decoration: BoxDecoration(
          color: context.theme.colors.secondary,
          borderRadius: BorderRadius.circular(10),
        ),
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_outlined,
            color: context.theme.colors.mutedForeground),
      );
}

/// 文件气泡。M3 只做"能看到 + 能点开"，不做下载进度和断点续传。
class _FileBubble extends StatelessWidget {
  final ChatMessage message;
  final bool mine;
  final String? token;
  final String deviceId;

  const _FileBubble({
    required this.message,
    required this.mine,
    this.token,
    this.deviceId = '',
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final meta = _parseMeta(message.content);
    final name = (meta['name'] as String?) ?? '文件';
    final size = (meta['size'] as int?) ?? 0;

    return Container(
      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.72),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: mine ? colors.primary : colors.secondary,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.insert_drive_file_outlined,
              size: 28,
              color: mine ? colors.primaryForeground : colors.secondaryForeground),
          const SizedBox(width: 10),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.theme.typography.sm.copyWith(
                      color: mine ? colors.primaryForeground : colors.secondaryForeground,
                    )),
                const SizedBox(height: 2),
                Text(Media.humanSize(size),
                    style: TextStyle(
                      fontSize: 10,
                      color: mine
                          ? colors.primaryForeground.withValues(alpha: 0.7)
                          : colors.mutedForeground,
                    )),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Map<String, dynamic> _parseMeta(String content) {
  try {
    final j = jsonDecode(content);
    if (j is Map) return j.cast<String, dynamic>();
  } catch (_) {}
  return const {};
}
