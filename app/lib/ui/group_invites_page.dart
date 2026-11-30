import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'avatar.dart';

/// 群邀请列表：别人邀请我进群，我在这里同意或拒绝。
///
/// 为什么单独一页而不是塞进好友页：群邀请和好友申请是两件事，
/// 混在一起会让人分不清"我同意的是加好友还是进群"。
class GroupInvitesPage extends StatefulWidget {
  const GroupInvitesPage({super.key});

  @override
  State<GroupInvitesPage> createState() => _GroupInvitesPageState();
}

class _GroupInvitesPageState extends State<GroupInvitesPage> {
  bool _loading = true;
  int? _busyId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    await app.refreshGroupInvites();
    if (!mounted) return;
    setState(() => _loading = false);
  }

  Future<void> _answer(GroupInvite inv, bool accept) async {
    final app = context.read<AppState>();
    setState(() => _busyId = inv.id);
    final err = await app.answerGroupInvite(inv, accept: accept);
    if (!mounted) return;
    setState(() => _busyId = null);
    showFToast(
      context: context,
      title: Text(err ?? (accept ? '已加入 ${inv.groupName}' : '已拒绝')),
      icon: Icon(err == null ? Icons.check_circle_outline : Icons.error_outline),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final invites = app.groupInvites;
    final colors = context.theme.colors;

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        title: const Text('群邀请'),
        suffixes: [
          FButton.icon(
            onPress: _loading ? null : _load,
            child: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      // ListTile / FilledButton 都是 Material 组件，FScaffold 不保证给祖先
      child: Material(
        type: MaterialType.transparency,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: invites.isEmpty
                    ? ListView(
                        children: [
                          const SizedBox(height: 90),
                          Icon(Icons.mark_email_read_outlined,
                              size: 40, color: colors.mutedForeground),
                          const SizedBox(height: 12),
                          Center(
                            child: Text(
                              '没有待处理的群邀请',
                              style: context.theme.typography.sm
                                  .copyWith(color: colors.mutedForeground),
                            ),
                          ),
                        ],
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: invites.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (ctx, i) => _InviteCard(
                          invite: invites[i],
                          busy: _busyId == invites[i].id,
                          onAccept: () => _answer(invites[i], true),
                          onReject: () => _answer(invites[i], false),
                        ),
                      ),
              ),
      ),
    );
  }
}

class _InviteCard extends StatelessWidget {
  const _InviteCard({
    required this.invite,
    required this.busy,
    required this.onAccept,
    required this.onReject,
  });

  final GroupInvite invite;
  final bool busy;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final style = context.theme.typography;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.secondary,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              UserAvatar(
                size: 40,
                name: invite.groupName,
                icon: Icons.groups_rounded,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      invite.groupName,
                      style: style.sm.copyWith(fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${invite.fromShownName} 邀请你加入'
                      '${invite.groupAlias.isNotEmpty ? ' · 短码 ${invite.groupAlias}' : ''}',
                      style: style.xs.copyWith(color: colors.mutedForeground),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (invite.message.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: colors.background,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(invite.message, style: style.xs),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FButton(
                  onPress: busy ? null : onAccept,
                  child: Text(busy ? '处理中…' : '同意'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FButton(
                  onPress: busy ? null : onReject,
                  child: const Text('拒绝'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
