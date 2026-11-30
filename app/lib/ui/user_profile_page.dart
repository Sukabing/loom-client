import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/config.dart';
import '../data/models.dart';
import '../state/app_state.dart';
import 'avatar.dart';
import 'chat_page.dart';

/// 别人的资料页。
///
/// 从私聊的标题、群成员、好友列表都能进来，所以这里不假设"我们一定是好友"：
/// 三种关系各有各的按钮 —— 自己 / 好友 / 陌生人。
///
/// 另一个要点是**资料可能是关着的**：对方在设置里关掉「公开资料」之后，
/// 服务端只会给别名。这不是没加载出来，要如实显示「未公开」，而不是显示空名字。
class UserProfilePage extends StatefulWidget {
  const UserProfilePage({super.key, required this.uid, this.fallbackName = ''});

  /// 目标用户的 uid。别名也能查（服务端有 by-alias 路由），但 uid 更稳。
  final int uid;

  /// 会话里已经知道的名字，加载期间先用它顶着，避免标题闪一下空白。
  final String fallbackName;

  @override
  State<UserProfilePage> createState() => _UserProfilePageState();
}

class _UserProfilePageState extends State<UserProfilePage> {
  UserProfile? _profile;
  List<Post> _posts = const [];
  bool _loading = true;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final app = context.read<AppState>();
    setState(() {
      _loading = true;
      _error = null;
    });

    final r = await app.api.userProfile(uid: widget.uid);
    if (!mounted) return;
    if (!r.ok || r.data == null) {
      setState(() {
        _loading = false;
        _error = r.message ?? '加载失败';
      });
      return;
    }
    final p = UserProfile.fromJson(r.data!);

    // 动态单独拉：资料加载成功但动态失败不该让整页报错
    var posts = <Post>[];
    final f = await app.api.feed(authorUid: p.uid);
    if (f.ok && f.data != null) {
      final list = (f.data!['posts'] as List?) ?? const [];
      posts = list
          .whereType<Map>()
          .map((e) => Post.fromJson(e.cast<String, dynamic>()))
          .toList();
    }
    if (!mounted) return;
    setState(() {
      _profile = p;
      _posts = posts;
      _loading = false;
    });
  }

  Future<void> _openChat() async {
    final app = context.read<AppState>();
    final p = _profile;
    if (p == null) return;
    if (p.handle.isEmpty) {
      _toast('对方还没设置账号 ID', '请让对方先在新版客户端里领取账号 ID');
      return;
    }
    final conv = await app.openByAlias(p.handle);
    if (!mounted) return;
    if (conv == null) {
      _toast('打不开会话', '找不到 ${p.handle}');
      return;
    }
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => ChatPage(conversation: conv, title: p.shownName)),
    );
  }

  Future<void> _addFriend() async {
    final app = context.read<AppState>();
    final p = _profile;
    if (p == null) return;
    setState(() => _busy = true);
    if (p.handle.isEmpty) {
      _toast('对方还没设置账号 ID', '请让对方先领取账号 ID 再添加');
      return;
    }
    final (ok, msg) = await app.sendFriendRequest(p.handle);
    if (!mounted) return;
    setState(() => _busy = false);
    _toast(ok ? '已发送好友申请' : '发送失败', ok ? '等对方同意' : msg);
    if (ok) await _load();
  }

  void _toast(String title, String desc) {
    showFToast(
      context: context,
      title: Text(title),
      description: Text(desc),
      icon: const Icon(Icons.info_outline),
    );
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
        suffixes: [
          FButton.icon(
            onPress: _loading ? null : _load,
            child: const Icon(Icons.refresh_rounded),
          ),
        ],
        title: Text(_profile?.shownName ?? widget.fallbackName),
      ),
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.error_outline, color: colors.mutedForeground, size: 32),
                      const SizedBox(height: 10),
                      Text(_error!, style: context.theme.typography.sm),
                      const SizedBox(height: 10),
                      FButton(onPress: _load, child: const Text('重试')),
                    ],
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      ProfileCard(profile: _profile!),
                      const SizedBox(height: 14),
                      _actions(),
                      const SizedBox(height: 22),
                      Row(
                        children: [
                          Text('空间动态', style: context.theme.typography.sm),
                          const SizedBox(width: 8),
                          Text(
                            '${_profile!.postCount} 条',
                            style: context.theme.typography.xs
                                .copyWith(color: colors.mutedForeground),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (_posts.isEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 26),
                          alignment: Alignment.center,
                          child: Text(
                            _profile!.isSelf ? '还没发过动态' : '这里还什么都没有',
                            style: context.theme.typography.sm
                                .copyWith(color: colors.mutedForeground),
                          ),
                        )
                      else
                        for (final p in _posts) _MiniPost(post: p),
                      const SizedBox(height: 24),
                    ],
                  ),
                ),
    );
  }

  Widget _actions() {
    final p = _profile!;
    if (p.isSelf) {
      return Row(
        children: [
          Expanded(
            child: FButton(
              onPress: () => _toast('资料在设置里改', '设置 → 个人资料'),
              child: const Text('编辑我的资料'),
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(
          child: FButton(
            onPress: p.friend ? _openChat : null,
            child: Text(p.friend ? '发消息' : '先加好友'),
          ),
        ),
        if (!p.friend) ...[
          const SizedBox(width: 10),
          Expanded(
            child: FButton(
              onPress: _busy ? null : _addFriend,
              child: Text(_busy ? '发送中…' : '加为好友'),
            ),
          ),
        ],
      ],
    );
  }
}

class ProfileCard extends StatelessWidget {
  const ProfileCard({super.key, required this.profile});

  final UserProfile profile;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final p = profile;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: colors.secondary,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: [
          UserAvatar(size: 76, name: p.shownName, fileId: p.avatar),
          const SizedBox(height: 12),
          Text(p.shownName, style: context.theme.typography.lg),
          const SizedBox(height: 4),
          Text(
            p.handle.isNotEmpty ? '@${p.handle}' : '请先设置账号 ID',
            style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
          ),
          const SizedBox(height: 10),
          if (!p.isPublic)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.visibility_off_outlined, size: 14, color: colors.mutedForeground),
                const SizedBox(width: 5),
                Text(
                  '对方没有公开资料',
                  style: context.theme.typography.xs
                      .copyWith(color: colors.mutedForeground),
                ),
              ],
            )
          else if (p.bio.isNotEmpty)
            Text(
              p.bio,
              textAlign: TextAlign.center,
              style: context.theme.typography.sm,
            )
          else
            Text(
              '还没写签名',
              style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              if (p.isSelf) _chip('这是你自己'),
              if (!p.isSelf && p.friend) _chip('好友'),
              if (!p.isSelf && !p.friend) _chip('还不是好友'),
              if (p.isSelf && !p.isPublic) _chip('资料未公开'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(String text) {
    return Builder(
      builder: (context) {
        final colors = context.theme.colors;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            border: Border.all(color: colors.border),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            text,
            style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
          ),
        );
      },
    );
  }
}

/// 资料页里的简版动态卡：只读，点不进详情，但内容和空间页一致。
class _MiniPost extends StatelessWidget {
  const _MiniPost({required this.post});

  final Post post;

  String get _time {
    final d = DateTime.fromMillisecondsSinceEpoch(post.createdAt);
    final diff = DateTime.now().difference(d);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    if (diff.inDays < 7) return '${diff.inDays} 天前';
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final app = context.read<AppState>();
    final headers = {
      if (app.token != null) 'Authorization': 'Bearer ${app.token}',
      if ((app.device?.deviceId ?? '').isNotEmpty)
        'X-Device-Id': app.device!.deviceId,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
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
              Text(_time,
                  style: context.theme.typography.xs
                      .copyWith(color: colors.mutedForeground)),
              const Spacer(),
              if (post.visibility == 2)
                Icon(Icons.lock_outline, size: 13, color: colors.mutedForeground),
              if (post.visibility == 0)
                Text('好友可见',
                    style: context.theme.typography.xs
                        .copyWith(color: colors.mutedForeground, fontSize: 10)),
            ],
          ),
          if (post.content.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(post.content, style: context.theme.typography.sm),
          ],
          if (post.images.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 88,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: post.images.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (ctx, i) => ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.network(
                    '${Config.httpBase}/api/files/${post.images[i]}',
                    width: 88,
                    height: 88,
                    fit: BoxFit.cover,
                    headers: headers,
                    errorBuilder: (_, __, ___) => Container(
                      width: 88,
                      height: 88,
                      color: colors.border,
                      child: Icon(Icons.broken_image_outlined,
                          size: 18, color: colors.mutedForeground),
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.favorite_border, size: 13, color: colors.mutedForeground),
              const SizedBox(width: 3),
              Text('${post.likeCount}',
                  style: context.theme.typography.xs
                      .copyWith(color: colors.mutedForeground, fontSize: 10)),
              const SizedBox(width: 12),
              Icon(Icons.mode_comment_outlined, size: 13, color: colors.mutedForeground),
              const SizedBox(width: 3),
              Text('${post.commentCount}',
                  style: context.theme.typography.xs
                      .copyWith(color: colors.mutedForeground, fontSize: 10)),
            ],
          ),
        ],
      ),
    );
  }
}
