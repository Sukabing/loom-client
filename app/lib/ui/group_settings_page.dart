import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'avatar.dart';
import 'user_profile_page.dart';

/// 群设置 —— 改群名/公告、看成员、踢人、禁言、设管理员、退群、解散。
///
/// 权限全在服务端校验，客户端只做"该不该显示这个按钮"，
/// 不做"这个按钮能不能生效"的判断——那是服务端的事。
class GroupSettingsPage extends StatefulWidget {
  final Conversation conversation;
  const GroupSettingsPage({super.key, required this.conversation});

  @override
  State<GroupSettingsPage> createState() => _GroupSettingsPageState();
}

class _GroupSettingsPageState extends State<GroupSettingsPage> {
  int get gid => widget.conversation.peerUid;
  List<GroupMember> members = [];
  // 群详情单独拉：会话列表给不了群号/公告/上限
  GroupInfo? info;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    final results = await Future.wait([app.api.groupMembers(gid), app.api.group(gid)]);
    if (!mounted) return;
    setState(() {
      final m = results[0];
      if (m.ok && m.data != null) {
        members = ((m.data!['members'] as List?) ?? [])
            .map((e) => GroupMember.fromJson(e as Map<String, dynamic>))
            .toList();
      }
      final g = results[1];
      if (g.ok && g.data != null) {
        info = GroupInfo.fromJson(g.data!);
      }
      loading = false;
    });
  }

  // 以群详情里的身份为准（会话列表的 my_role 可能是旧的）
  bool get canManage => (info?.myRole ?? widget.conversation.myRole) >= 1;

  /// 群成员都能邀请；只是要走"对方同意"。
  bool get _canInvite => true;
  bool get isOwner => (info?.myRole ?? widget.conversation.myRole) == 2;

  Future<void> _editName() async {
    final app = context.read<AppState>();
    final ctrl = TextEditingController(text: info?.name ?? widget.conversation.peerName);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改群名'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(border: OutlineInputBorder()),
          onSubmitted: (x) => Navigator.pop(ctx, x),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('保存')),
        ],
      ),
    );
    if (v == null || v.trim().isEmpty) return;
    final err = await app.updateGroup(gid, name: v.trim());
    if (!mounted) return;
    // 重新拉一次详情：只弹提示不刷新，卡片上还是旧群名
    if (err == null) await _load();
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(err ?? '已修改'),
      icon: Icon(err == null ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  Future<void> _editNotice() async {
    final app = context.read<AppState>();
    final cur = info?.notice ?? (widget.conversation.notice);
    if (!mounted) return;

    final ctrl = TextEditingController(text: cur);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('群公告'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          minLines: 4,
          maxLines: 8,
          maxLength: 500,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('保存')),
        ],
      ),
    );
    if (v == null) return;
    final err = await app.updateGroup(gid, notice: v);
    if (!mounted) return;
    if (err == null) await _load();
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(err ?? '公告已更新'),
      icon: Icon(err == null ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  Future<void> _memberAction(GroupMember m) async {
    final app = context.read<AppState>();
    final me = app.me?.uid ?? 0;
    if (m.uid == me) return;

    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.volume_off_outlined),
              title: const Text('禁言 10 分钟'),
              onTap: () => Navigator.pop(ctx, 'mute10'),
              enabled: canManage && m.role < widget.conversation.myRole,
            ),
            ListTile(
              leading: const Icon(Icons.volume_off),
              title: const Text('禁言 1 小时'),
              onTap: () => Navigator.pop(ctx, 'mute60'),
              enabled: canManage && m.role < widget.conversation.myRole,
            ),
            ListTile(
              leading: const Icon(Icons.volume_up_outlined),
              title: const Text('解除禁言'),
              onTap: () => Navigator.pop(ctx, 'unmute'),
              enabled: canManage,
            ),
            if (isOwner)
              ListTile(
                leading: Icon(m.role == 1 ? Icons.remove_moderator : Icons.add_moderator),
                title: Text(m.role == 1 ? '撤销管理员' : '设为管理员'),
                onTap: () => Navigator.pop(ctx, m.role == 1 ? 'unadmin' : 'admin'),
              ),
            ListTile(
              leading: const Icon(Icons.person_remove_outlined),
              title: const Text('移出群聊'),
              enabled: canManage && m.role < widget.conversation.myRole,
              onTap: () => Navigator.pop(ctx, 'kick'),
            ),
          ],
        ),
      ),
    );
    if (action == null) return;

    String? err;
    switch (action) {
      case 'mute10':
        err = (await app.api.muteMember(gid, m.uid, 600)).ok ? null : '禁言失败';
      case 'mute60':
        err = (await app.api.muteMember(gid, m.uid, 3600)).ok ? null : '禁言失败';
      case 'unmute':
        err = (await app.api.muteMember(gid, m.uid, 0)).ok ? null : '操作失败';
      case 'admin':
      case 'unadmin':
        err = (await app.api.setAdmin(gid, m.uid, action == 'admin')).ok ? null : '操作失败';
      case 'kick':
        err = (await app.api.kickMember(gid, m.uid)).ok ? null : '移出失败';
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(err ?? '已完成'),
      icon: Icon(err == null ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  Future<void> _leaveOrDismiss() async {
    final app = context.read<AppState>();
    final isOwnerAction = isOwner;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isOwnerAction ? '解散群？' : '退出群聊？'),
        content: Text(isOwnerAction ? '解散后群和消息都不可访问。群主不能直接退群，只能解散或先转让。' : '退出后将不再收到这个群的消息。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(isOwnerAction ? '解散' : '退出')),
        ],
      ),
    );
    if (ok != true) return;

    final r = isOwnerAction ? await app.api.dismissGroup(gid) : await app.api.leaveGroup(gid);
    if (!mounted) return;
    if (r.ok) {
      await app.refreshConversations();
      if (!mounted) return;
      Navigator.of(context).popUntil((x) => x.isFirst);
    } else {
      showFToast(context: context, title: Text(r.message ?? '操作失败'), icon: const Icon(Icons.error_outline));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        title: const Text('群设置'),
      ),
      // ListTile / IconButton 都是 Material 组件。FScaffold 不保证给 Material 祖先，
      // 缺了它这些 widget 会直接 build 失败 —— release 构建下表现出来是「整块灰」，
      // 于是群里一个功能都看不见。包一层透明的 Material 是最小代价的修法。
      child: loading
          ? const Center(child: CircularProgressIndicator())
          : Material(
              type: MaterialType.transparency,
              child: ListView(
                children: [
                  GroupCard(
                    name: info?.name ?? widget.conversation.peerName,
                    alias: info?.alias ?? '',
                    groupNo: (info?.groupNo.isNotEmpty ?? false)
                        ? info!.groupNo
                        : (widget.conversation.groupNo.isNotEmpty ? widget.conversation.groupNo : '$gid'),
                    memberCount: members.isNotEmpty
                        ? members.length
                        : (info?.memberCount ?? widget.conversation.memberCount),
                    maxMembers: info?.maxMembers ?? 200,
                    notice: info?.notice ?? widget.conversation.notice,
                    myRole: info?.myRole ?? widget.conversation.myRole,
                    onEditName: canManage
                        ? () {
                            _editName();
                          }
                        : null,
                    onEditNotice: canManage
                        ? () {
                            _editNotice();
                          }
                        : null,
                  ),
                  ListTile(
                    leading: const Icon(Icons.person_add_alt),
                    title: const Text('邀请好友进群'),
                    subtitle: Text(
                      '发邀请给对方，他同意后才进群',
                      style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
                    ),
                    trailing: const Icon(Icons.chevron_right, size: 18),
                    onTap: _canInvite ? _invite : null,
                    enabled: _canInvite,
                  ),
                  // 群公告
                  ListTile(
                    leading: const Icon(Icons.campaign_outlined),
                    title: const Text('群公告'),
                    subtitle: const Text('点开填写'),
                    trailing: canManage ? const Icon(Icons.chevron_right) : null,
                    onTap: canManage
                        ? () {
                            _editNotice();
                          }
                        : null,
                  ),
                  ListTile(
                    leading: const Icon(Icons.tag),
                    title: const Text('群号'),
                    subtitle: Text(
                      (info?.groupNo.isNotEmpty ?? false) ? info!.groupNo : '$gid',
                      style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.groups_outlined),
                    title: const Text('群成员'),
                    subtitle: Text('${members.length} 人'),
                  ),
                  FDivider(),
                  // 成员按角色分组：群主一个人、管理员一批、其余成员。
                  // 一长串不分层的列表在 200 人的群里根本没法看。
                  ..._memberSections(),
                  FDivider(),
                  ListTile(
                    leading: Icon(isOwner ? Icons.delete_forever : Icons.logout, color: colors.error),
                    title: Text(isOwner ? '解散群' : '退出群聊', style: TextStyle(color: colors.error)),
                    onTap: () {
                      _leaveOrDismiss();
                    },
                  ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
    );
  }

  /// 成员按角色分组渲染，每组带小标题。
  /// 邀请好友：列出好友、多选、一次提交。
  ///
  /// 已经在群里的人不出现在候选里 —— 否则点了会静默失败，用户不知道该怪谁。
  Future<void> _invite() async {
    final app = context.read<AppState>();
    // 好友列表可能是空的（这次启动还没拉过），先补一次，
    // 否则下面会误报「没有可邀请的人」
    if (app.friends.isEmpty) await app.refreshFriends();
    if (!mounted) return;
    final inGroup = members.map((m) => m.uid).toSet();
    final candidates = app.friends.where((f) => !inGroup.contains(f.uid)).toList();
    if (candidates.isEmpty) {
      showFToast(
        context: context,
        title: const Text('没有可邀请的人'),
        description: const Text('好友都已经在群里，或者还没有好友'),
        icon: const Icon(Icons.info_outline),
      );
      return;
    }

    final picked = <int>{};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setInner) => AlertDialog(
          title: const Text('邀请好友'),
          content: SizedBox(
            width: 380,
            height: 320,
            child: ListView(
              children: [
                for (final f in candidates)
                  CheckboxListTile(
                    value: picked.contains(f.uid),
                    title: Text(f.shownName),
                    subtitle: Text(
                      f.handle.isEmpty ? '请先设置账号 ID' : '@${f.handle}',
                      style: context.theme.typography.xs.copyWith(
                        color: context.theme.colors.mutedForeground,
                      ),
                    ),
                    secondary: UserAvatar(size: 32, name: f.shownName, fileId: f.avatar),
                    onChanged: (v) => setInner(() {
                      if (v == true) {
                        picked.add(f.uid);
                      } else {
                        picked.remove(f.uid);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              onPressed: picked.isEmpty ? null : () => Navigator.pop(ctx, true),
              child: Text('邀请 ${picked.length} 人'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || picked.isEmpty || !mounted) return;

    final (sent, err) = await app.inviteToGroup(gid, picked.toList());
    if (!mounted) return;
    showFToast(
      context: context,
      title: Text(err ?? '已发出 $sent 份邀请'),
      description: err == null ? const Text('对方同意之后才会进群') : null,
      icon: Icon(err == null ? Icons.check_circle_outline : Icons.error_outline),
    );
    if (err == null) await _load();
  }

  List<Widget> _memberSections() {
    final colors = context.theme.colors;
    final owners = members.where((m) => m.role == 2).toList();
    final admins = members.where((m) => m.role == 1).toList();
    final normal = members.where((m) => m.role < 1).toList();

    Widget header(String text, int count) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        '$text · $count',
        style: context.theme.typography.xs.copyWith(
          color: colors.mutedForeground,
          fontWeight: FontWeight.w600,
        ),
      ),
    );

    final out = <Widget>[];
    for (final (title, list) in [('群主', owners), ('管理员', admins), ('成员', normal)]) {
      if (list.isEmpty) continue;
      out.add(header(title, list.length));
      out.addAll(list.map(_memberTile));
    }
    if (out.isEmpty) {
      out.add(
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text('加载中…', style: context.theme.typography.sm.copyWith(color: colors.mutedForeground)),
        ),
      );
    }
    return out;
  }

  Widget _memberTile(GroupMember m) {
    final colors = context.theme.colors;
    final me = context.read<AppState>().me?.uid ?? 0;
    final handle = m.customId;
    final showName = m.name.isNotEmpty
        ? m.name
        : (handle.isNotEmpty ? '@$handle' : '请先设置账号 ID');
    return ListTile(
      leading: UserAvatar(size: 36, name: showName, fileId: m.avatar),
      title: Row(
        children: [
          Flexible(child: Text(showName, overflow: TextOverflow.ellipsis)),
          if (m.uid == me) ...[const SizedBox(width: 6), _tag('我', Colors.green)],
          if (m.role == 2) ...[
            const SizedBox(width: 6),
            _tag('群主', Colors.orange),
          ] else if (m.role == 1) ...[
            const SizedBox(width: 6),
            _tag('管理', Colors.blue),
          ],
          if (m.muted) ...[const SizedBox(width: 6), _tag('禁言', Colors.grey)],
        ],
      ),
      subtitle: handle.isEmpty ? null : Text(
        '@$handle',
        style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
      ),
      // 点头像/名字看资料，长按/点右侧做管理操作。
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => UserProfilePage(uid: m.uid, fallbackName: showName),
        ),
      ),
      onLongPress: canManage && m.uid != me ? () => _memberAction(m) : null,
      trailing: canManage && m.uid != me
          ? IconButton(
              icon: Icon(Icons.more_horiz, size: 18, color: colors.mutedForeground),
              onPressed: () => _memberAction(m),
            )
          : null,
    );
  }

  Widget _tag(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(4)),
    child: Text(text, style: TextStyle(fontSize: 9, color: color)),
  );
}

/// 群资料卡：头像 + 群名 + 群号 + 人数 + 公告。
///
/// 单独抽出来是因为群设置页最上面那块信息量最大，挤在一排 ListTile 里
/// 既不好看也不好点（改群名和看群号混在一起）。
class GroupCard extends StatelessWidget {
  const GroupCard({
    super.key,
    required this.name,
    this.alias = '',
    required this.groupNo,
    required this.memberCount,
    required this.maxMembers,
    required this.notice,
    required this.myRole,
    this.onEditName,
    this.onEditNotice,
  });

  final String name;

  /// 群短码：和用户 alias 同级别的对外标识，外部接入（聊天机器人）用它引用群。
  final String alias;
  final String groupNo;
  final int memberCount;
  final int maxMembers;
  final String notice;
  final int myRole;
  final VoidCallback? onEditName;
  final VoidCallback? onEditNotice;

  String get _roleLabel => switch (myRole) {
    2 => '群主',
    1 => '管理员',
    _ => '成员',
  };

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 14, 14, 6),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: colors.secondary, borderRadius: BorderRadius.circular(14)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              UserAvatar(size: 54, name: name, icon: Icons.groups_rounded),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            name,
                            style: style.lg.copyWith(fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (onEditName != null) ...[
                          const SizedBox(width: 4),
                          InkWell(
                            onTap: onEditName,
                            child: Icon(Icons.edit_outlined, size: 15, color: colors.mutedForeground),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '群号 $groupNo · $memberCount/$maxMembers 人',
                      style: style.xs.copyWith(color: colors.mutedForeground),
                    ),
                    if (alias.isNotEmpty)
                      GestureDetector(
                        onTap: () async {
                          await Clipboard.setData(ClipboardData(text: alias));
                          if (!context.mounted) return;
                          showFToast(
                            context: context,
                            title: Text('群短码 $alias 已复制'),
                            icon: const Icon(Icons.copy_rounded),
                          );
                        },
                        child: Row(
                          children: [
                            Text('短码 $alias', style: style.xs.copyWith(color: colors.mutedForeground)),
                            const SizedBox(width: 4),
                            Icon(Icons.copy_rounded, size: 11, color: colors.mutedForeground),
                          ],
                        ),
                      ),
                    const SizedBox(height: 2),
                    Text('我的身份：$_roleLabel', style: style.xs.copyWith(color: colors.mutedForeground)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(color: colors.background, borderRadius: BorderRadius.circular(8)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.campaign_outlined, size: 13, color: colors.mutedForeground),
                    const SizedBox(width: 5),
                    Text('群公告', style: style.xs.copyWith(color: colors.mutedForeground)),
                    const Spacer(),
                    if (onEditNotice != null)
                      InkWell(
                        onTap: onEditNotice,
                        child: Text('编辑', style: style.xs.copyWith(color: colors.primary)),
                      ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  notice.isEmpty ? '还没有公告' : notice,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: notice.isEmpty ? style.xs.copyWith(color: colors.mutedForeground) : style.sm,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
