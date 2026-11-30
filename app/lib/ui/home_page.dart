import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../data/db.dart';
import 'avatar.dart';
import '../core/version.dart';
import '../state/app_state.dart';
import 'friends_page.dart';
import 'group_invites_page.dart';
import 'settings_page.dart';
import 'space_page.dart';
import 'chat_page.dart';

/// 会话列表。
///
/// 顶部显示自己的公开短码（alias）——这是别人找到你的唯一方式。
/// 显示名可以随便改，但 alias 是固定的。
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  /// 一次挂载只提醒一次，不因为重建反复弹。
  bool _askedCustomId = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final app = context.read<AppState>();
      app.refreshConversations();
      // 老账号升级上来会没有 ID：先提示一次，别在设置里埋着等人自己找。
      if (!_askedCustomId && (app.me?.customId ?? '').isEmpty) {
        _askedCustomId = true;
        _promptCustomId();
      }
    });
  }

  Future<void> _promptCustomId() async {
    if (!mounted) return;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('给自己设一个账号 ID'),
        content: const Text(
          '别人会用这个 ID 找你。显示名可以随时改，ID 30 天内只能改一次。',
          style: TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('稍后')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('去设置')),
        ],
      ),
    );
    if (go != true || !mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const SettingsPage()),
    );
  }

  Future<void> _newChat() async {
    final ctrl = TextEditingController();
    final alias = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('发起对话'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('输入对方的账号 ID；老账号也可以填 4 位旧短码',
                style: TextStyle(fontSize: 13, color: Colors.grey)),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '例如 alice',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('开始'),
          ),
        ],
      ),
    );

    if (alias == null || alias.trim().isEmpty) return;
    if (!mounted) return;

    final (c, error) = await context.read<AppState>().openByAliasWithError(alias.trim());
    if (!mounted) return;

    if (c == null) {
      showFToast(
        context: context,
        title: Text(error ?? '发起私聊失败'),
        icon: const Icon(Icons.error_outline),
      );
      return;
    }

    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ChatPage(conversation: c)),
    );
  }

  Future<void> _newGroup() async {
    final app = context.read<AppState>();
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('建群'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('给群起个名字，建好后可以拉人',
                style: TextStyle(fontSize: 13, color: Colors.grey)),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 30,
              decoration: const InputDecoration(
                hintText: '群名', border: OutlineInputBorder()),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;

    final conv = await app.createGroup(name.trim());
    if (!mounted) return;
    if (conv == null) {
      showFToast(context: context,
          title: const Text('建群失败'),
          icon: const Icon(Icons.error_outline));
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ChatPage(conversation: conv)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final me = app.me;
    final contacts = {for (final friend in app.friends) friend.uid: friend};
    final existing = app.conversations.where((c) => !c.isGroup).map((c) => c.peerUid).toSet();
    final cs = [
      ...app.conversations,
      if (me != null)
        for (final friend in app.friends)
          if (!existing.contains(friend.uid))
            Conversation(
              id: c2cId(me.uid, friend.uid),
              peerUid: friend.uid,
              peerAlias: friend.alias,
              peerCustomId: friend.customId,
              peerName: friend.shownName,
              lastText: '',
              lastTime: 0,
              lastSeq: 0,
            ),
    ];

    return FScaffold(
      header: FHeader(
        title: Row(
          children: [
            const Text('消息'),
            if (app.totalUnread > 0) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFFEF4444),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text('${app.totalUnread}',
                    style: const TextStyle(fontSize: 11, color: Colors.white)),
              ),
            ],
          ],
        ),
        suffixes: [
          IconButton(
            tooltip: '刷新会话与联系人',
            icon: const Icon(Icons.refresh),
            onPressed: () async {
              await Future.wait([
                app.refreshConversations(),
                app.refreshFriends(),
                app.refreshFriendRequests(),
                app.refreshGroupInvites(),
              ]);
            },
          ),
          // 群邀请入口：有邀请时才带红点。和好友申请分开，避免"我同意的是哪个"
          _IconWithBadge(
            icon: Icons.group_add_outlined,
            count: app.groupInvites.length,
            onPress: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const GroupInvitesPage()),
              );
              if (!context.mounted) return;
              await app.refreshConversations();
            },
          ),
          const SizedBox(width: 4),
          _IconWithBadge(
            icon: Icons.people_outline,
            count: app.pendingRequestCount,
            onPress: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const FriendsPage()),
              );
              if (!context.mounted) return;
              await app.refreshFriends();
              await app.refreshFriendRequests();
            },
          ),
          const SizedBox(width: 4),
          FButton.icon(
            onPress: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SpacePage()),
              );
            },
            child: const Icon(Icons.article_outlined),
          ),
          const SizedBox(width: 4),
          FButton.icon(
            onPress: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SettingsPage()),
              );
            },
            child: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Row(
          children: [
            Expanded(
              child: FButton(
                onPress: () { _newChat(); },
                prefix: const Icon(Icons.add),
                child: const Text('发起对话'),
              ),
            ),
            const SizedBox(width: 8),
            FButton.icon(
              onPress: () { _newGroup(); },
              child: const Icon(Icons.group_add_outlined),
            ),
          ],
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          _MeCard(
            alias: me?.customId ?? '',
            displayName: me?.displayName ?? '-',
            online: app.conn == ConnState.online,
            serverVersion: app.serverVersion,
            serverMilestone: app.serverMilestone,
          ),
          if (app.conn != ConnState.online) ...[
            const SizedBox(height: 10),
            _ConnBanner(state: app.conn, onRetry: () { app.retryConnect(); }),
          ],
          const SizedBox(height: 12),
          if (cs.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Column(
                children: [
                  Icon(Icons.chat_bubble_outline_rounded,
                      size: 40, color: context.theme.colors.mutedForeground),
                  const SizedBox(height: 12),
                  Text(
                    '还没有对话',
                    style: context.theme.typography.sm.copyWith(
                        color: context.theme.colors.mutedForeground),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '把自己的短码发给朋友，或者输入对方的短码开始',
                    textAlign: TextAlign.center,
                    style: context.theme.typography.xs.copyWith(
                        color: context.theme.colors.mutedForeground),
                  ),
                ],
              ),
            )
          else
            FTileGroup(
              children: [
                for (final c in cs) _ConversationTile(c: c, friend: c.isGroup ? null : contacts[c.peerUid]),
              ],
            ),
        ],
      ),
    );
  }
}

/// 离线横幅。
///
/// 关键设计：它只是提示，不是封锁。
/// 离线时消息列表照旧可读、会话照旧可开、输入框照旧能打字（发送会标红等重发）。
/// 从"断网 = 什么都干不了"变成"断网 = 少了个实时通道"，用户才不会被锁在门外。
class _ConnBanner extends StatelessWidget {
  final ConnState state;
  final VoidCallback onRetry;

  const _ConnBanner({required this.state, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final offline = state == ConnState.offline;
    final bg = offline ? const Color(0xFFFFFBEB) : const Color(0xFFF1F5F9);
    final fg = offline ? const Color(0xFF92400E) : const Color(0xFF475569);
    final icon = offline ? Icons.cloud_off_rounded : Icons.sync_rounded;
    final text = offline ? '无法连接云服务器 · 离线模式' : '正在连接服务器…';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: offline ? const Color(0xFFFDE68A) : const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 12, color: fg)),
          ),
          if (offline)
            GestureDetector(
              onTap: onRetry,
              child: Text(
                '重试',
                style: TextStyle(
                  fontSize: 12,
                  color: fg,
                  fontWeight: FontWeight.w600,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MeCard extends StatelessWidget {
  final String alias;
  final String displayName;
  final bool online;
  final String? serverVersion;
  final String? serverMilestone;

  const _MeCard({
    required this.alias,
    required this.displayName,
    required this.online,
    this.serverVersion,
    this.serverMilestone,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.secondary,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          FAvatar.raw(
            size: 44,
            child: Text(
              displayName.isNotEmpty ? displayName.characters.first : '?',
              style: TextStyle(fontSize: 18, color: colors.secondaryForeground),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(displayName, style: context.theme.typography.base),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: online ? Colors.green : Colors.grey,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      online ? '已连接' : '连接中…',
                      style: context.theme.typography.xs
                          .copyWith(color: colors.mutedForeground),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      online && serverMilestone != null
                          ? '$versionLabel / 服务端 v${serverVersion ?? "?"}'
                          : versionLabel,
                      style: context.theme.typography.xs.copyWith(
                        color: colors.mutedForeground,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          // 账号 ID（未领取时退回旧短码）：别人加你的入口
          InkWell(
            onTap: alias.isEmpty
                ? null
                : () {
                    Clipboard.setData(ClipboardData(text: alias));
                    showFToast(
                      context: context,
                      title: const Text('已复制账号 ID'),
                      description: Text(alias),
                      icon: const Icon(Icons.copy_rounded),
                    );
                  },
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: colors.background,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    alias.isEmpty ? '请先设置账号 ID' : alias,
                    style: context.theme.typography.sm.copyWith(
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                      color: colors.foreground,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(Icons.copy_rounded, size: 12, color: colors.mutedForeground),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConversationTile extends StatelessWidget with FTileMixin {
  final Conversation c;

  final Friend? friend;
  const _ConversationTile({required this.c, this.friend});

  String _time(int ms) {
    if (ms == 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    if (d.year == now.year && d.month == now.month && d.day == now.day) {
      return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    }
    return '${d.month}/${d.day}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    return FTile(
      prefix: UserAvatar(
        size: 40,
        fileId: friend?.avatar ?? c.peerAvatar,
        name: friend?.shownName ?? c.peerName,
        icon: c.isGroup ? Icons.groups_rounded : null,
      ),
      title: Row(
        children: [
          if (c.isPinned) ...[
            Icon(Icons.push_pin, size: 12, color: colors.mutedForeground),
            const SizedBox(width: 4),
          ],
          Flexible(child: Text(friend?.shownName ?? c.peerName, overflow: TextOverflow.ellipsis)),
          if (c.isGroup) ...[
            const SizedBox(width: 6),
            Text('${c.memberCount}人',
                style: context.theme.typography.xs
                    .copyWith(color: colors.mutedForeground, fontSize: 10)),
          ],
          if (c.isMuted) ...[
            const SizedBox(width: 4),
            Icon(Icons.notifications_off_outlined, size: 12, color: colors.mutedForeground),
          ],
        ],
      ),
      subtitle: Text(
        c.lastText.isEmpty ? '还没有消息' : ChatMessage.displayMessageText(c.lastText),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_time(c.lastTime), style: context.theme.typography.xs
              .copyWith(color: colors.mutedForeground)),
          if (c.unread > 0) ...[
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: c.isMuted ? colors.mutedForeground : const Color(0xFFEF4444),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                c.unread > 99 ? '99+' : '${c.unread}',
                style: const TextStyle(fontSize: 10, color: Colors.white),
              ),
            ),
          ],
        ],
      ),
      onPress: () {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => ChatPage(conversation: c)),
        );
      },
      onLongPress: () => _showConversationMenu(context, c),
    );
  }

  Future<void> _showConversationMenu(BuildContext context, Conversation c) async {
    final app = context.read<AppState>();
    final colors = context.theme.colors;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(c.isPinned ? Icons.push_pin : Icons.push_pin_outlined),
              title: Text(c.isPinned ? '取消置顶' : '置顶聊天'),
              onTap: () async {
                Navigator.pop(ctx);
                await app.setPinned(c.id, !c.isPinned);
              },
            ),
            ListTile(
              leading: Icon(c.isMuted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined),
              title: Text(c.isMuted ? '取消免打扰' : '消息免打扰'),
              onTap: () async {
                Navigator.pop(ctx);
                await app.setMuted(c.id, !c.isMuted);
              },
            ),
            ListTile(
              leading: const Icon(Icons.block),
              title: const Text('加入黑名单'),
              textColor: colors.error,
              onTap: () async {
                Navigator.pop(ctx);
                await app.blockUser(uid: c.peerUid);
              },
            ),
          ],
        ),
      ),
    );
  }
}


class _IconWithBadge extends StatelessWidget {
  final IconData icon;
  final int count;
  final VoidCallback onPress;

  const _IconWithBadge({required this.icon, required this.count, required this.onPress});

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        FButton.icon(onPress: onPress, child: Icon(icon)),
        if (count > 0)
          Positioned(
            right: -2,
            top: -2,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: const Color(0xFFEF4444),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(count > 9 ? '9+' : '$count',
                  style: const TextStyle(fontSize: 9, color: Colors.white)),
            ),
          ),
      ],
    );
  }
}
