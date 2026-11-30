import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../data/db.dart';
import '../state/app_state.dart';
import 'avatar.dart';
import 'chat_page.dart';

/// 好友页：待处理申请在最上面，下面是好友列表。
///
/// 一个刻意的取舍：申请和好友放在同一页。
/// 分成两个 Tab 会让人漏看申请。
class FriendsPage extends StatefulWidget {
  const FriendsPage({super.key});

  @override
  State<FriendsPage> createState() => _FriendsPageState();
}

class _FriendsPageState extends State<FriendsPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final app = context.read<AppState>();
      app.refreshFriends();
      app.refreshFriendRequests();
    });
  }

  Future<void> _addFriend() async {
    final app = context.read<AppState>();
    final ctrl = TextEditingController();
    final msgCtrl = TextEditingController();

    final alias = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('加好友'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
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
            ),
            const SizedBox(height: 10),
            TextField(
              controller: msgCtrl,
              decoration: const InputDecoration(
                hintText: '验证消息（可不填）',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('发送申请'),
          ),
        ],
      ),
    );

    if (alias == null || alias.trim().isEmpty) return;
    final (ok, msg) = await app.sendFriendRequest(alias.trim(), message: msgCtrl.text.trim());
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(ok ? '已发送' : '发送失败'),
      description: Text(msg),
      icon: Icon(ok ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  Future<void> _openChat(Friend f) async {
    final app = context.read<AppState>();
    final cid = c2cId(app.me!.uid, f.uid);
    if (f.handle.isEmpty) {
      showFToast(
        context: context,
        title: const Text('对方还没设置账号 ID'),
        description: const Text('请让对方先在新版客户端里领取账号 ID'),
      );
      return;
    }
    final conv = await app.openByAlias(f.handle);
    if (!mounted) return;
    if (conv == null) {
      showFToast(
        context: context,
        title: const Text('打不开会话'),
        description: Text('找不到 @${f.handle}'),
        icon: const Icon(Icons.error_outline),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ChatPage(conversation: conv, title: f.shownName)),
    );
    // 用不到 cid 变量，这里只是表明会话 ID 的推导方式
    assert(cid.isNotEmpty);
  }

  Future<void> _friendMenu(Friend f) async {
    final app = context.read<AppState>();
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.chat_bubble_outline),
              title: const Text('发消息'),
              onTap: () => Navigator.pop(ctx, 'chat'),
            ),
            ListTile(
              leading: const Icon(Icons.block),
              title: const Text('加入黑名单'),
              subtitle: const Text('会同时删除好友关系'),
              onTap: () => Navigator.pop(ctx, 'block'),
            ),
            ListTile(
              leading: const Icon(Icons.person_remove_outlined),
              title: const Text('删除好友'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;

    if (action == 'chat') {
      await _openChat(f);
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(action == 'block' ? '拉黑 ${f.shownName}？' : '删除 ${f.shownName}？'),
        content: Text(action == 'block'
            ? '拉黑会删除好友关系，对方发消息会被拒收。'
            : '对方会从你的好友列表消失。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action == 'block' ? '拉黑' : '删除'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    final ok = action == 'block'
        ? await app.blockUser(uid: f.uid)
        : await app.deleteFriend(f.uid);
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(ok ? '已完成' : '操作失败'),
      icon: Icon(ok ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final colors = context.theme.colors;
    final incoming = app.friendRequests.where((r) => r.pending && r.toUid == app.me?.uid).toList();

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        title: const Text('好友'),
        suffixes: [
          FButton.icon(onPress: () { _addFriend(); }, child: const Icon(Icons.person_add_alt)),
        ],
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          if (incoming.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
              child: Text('好友申请 · ${incoming.length}',
                  style: context.theme.typography.sm
                      .copyWith(color: colors.mutedForeground)),
            ),
            for (final r in incoming) _RequestTile(request: r),
            const SizedBox(height: 12),
            FDivider(),
            const SizedBox(height: 8),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
            child: Text('好友 · ${app.friends.length}',
                style: context.theme.typography.sm.copyWith(color: colors.mutedForeground)),
          ),
          if (app.friends.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Column(
                children: [
                  Icon(Icons.people_outline, size: 40, color: colors.mutedForeground),
                  const SizedBox(height: 12),
                  Text('还没有好友',
                      style: context.theme.typography.sm
                          .copyWith(color: colors.mutedForeground)),
                  const SizedBox(height: 4),
                  Text('点右上角加人，需要对方的 4 位短码',
                      style: context.theme.typography.xs
                          .copyWith(color: colors.mutedForeground)),
                ],
              ),
            )
          else
            FTileGroup(
              children: [
                for (final f in app.friends)
                  FTile(
                    prefix: UserAvatar(size: 38, fileId: f.avatar, name: f.shownName),
                    title: Row(
                      children: [
                        if (f.isStarred) ...[
                          const Icon(Icons.star, size: 14, color: Colors.amber),
                          const SizedBox(width: 4),
                        ],
                        Flexible(child: Text(f.shownName, overflow: TextOverflow.ellipsis)),
                      ],
                    ),
                    subtitle: Text(f.handle.isEmpty ? f.shownName : '${f.shownName} · @${f.handle}',
                        style: context.theme.typography.xs
                            .copyWith(color: colors.mutedForeground)),
                    onPress: () { _openChat(f); },
                    suffix: IconButton(
                      tooltip: '好友操作',
                      onPressed: () => _friendMenu(f),
                      icon: const Icon(Icons.more_horiz),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _RequestTile extends StatelessWidget {
  final FriendRequest request;
  const _RequestTile({required this.request});

  @override
  Widget build(BuildContext context) {
    final app = context.read<AppState>();
    final colors = context.theme.colors;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.secondary,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          FAvatar.raw(
            size: 38,
            child: Text(request.fromName.isNotEmpty ? request.fromName[0] : '?'),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${request.fromName} (${request.fromCustomId.isNotEmpty ? '@${request.fromCustomId}' : '请先设置账号 ID'})',
                    style: context.theme.typography.sm),
                if (request.message.isNotEmpty)
                  Text(request.message,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.theme.typography.xs
                          .copyWith(color: colors.mutedForeground)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF166534), foregroundColor: Colors.white),
            onPressed: () async {
              final ok = await app.acceptRequest(request.id);
              if (!context.mounted) return;
              showFToast(
                context: context,
                title: Text(ok ? '已添加' : '操作失败'),
                icon: Icon(ok ? Icons.check_circle_outline : Icons.error_outline),
              );
            },
            child: const Text('同意'),
          ),
          const SizedBox(width: 6),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFB91C1C), foregroundColor: Colors.white),
            onPressed: () { app.rejectRequest(request.id); },
            child: const Text('拒绝'),
          ),
        ],
      ),
    );
  }
}
