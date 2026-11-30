import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/config.dart';
import '../data/media.dart';
import '../data/models.dart';
import '../state/app_state.dart';

/// 空间 —— 动态流、发说说、点赞、评论。
///
/// 只有这一层。不做相册、访客、日志——那些是"功能"，这里先把结构立住。
class SpacePage extends StatefulWidget {
  const SpacePage({super.key});

  @override
  State<SpacePage> createState() => _SpacePageState();
}

class _SpacePageState extends State<SpacePage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<AppState>().refreshFeed();
    });
  }

  Future<void> _compose() async {
    final app = context.read<AppState>();
    final ctrl = TextEditingController();
    final picked = <String>[]; // 本地路径

    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setInner) => AlertDialog(
          title: const Text('发点什么'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  minLines: 3,
                  maxLines: 6,
                  maxLength: 2000,
                  decoration: const InputDecoration(
                    hintText: '这一刻的想法…',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                      onPressed: picked.length >= 9
                          ? null
                          : () async {
                              final x = await Media.pickImage();
                              if (x != null) setInner(() => picked.add(x.path));
                            },
                    ),
                    Text('${picked.length}/9',
                        style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: const Text('发布'),
            ),
          ],
        ),
      ),
    );

    if (text == null) return;
    if (text.trim().isEmpty && picked.isEmpty) return;

    // 先把图传上去，拿到 file_id
    final fileIds = <String>[];
    for (final path in picked) {
      final r = await app.uploadForPost(path);
      if (r != null) fileIds.add(r);
    }

    final err = await app.publishPost(text.trim(), images: fileIds);
    if (!mounted) return;
    if (err != null) {
      showFToast(context: context,
          title: const Text('发布失败'),
          description: Text(err),
          icon: const Icon(Icons.error_outline));
    }
  }

  Future<void> _allComments(Post post) async {
    final result = await context.read<AppState>().api.comments(post.id);
    if (!mounted) return;
    if (!result.ok) {
      showFToast(context: context, title: Text(result.message ?? '无法获取评论'));
      return;
    }
    final comments = (result.data?['comments'] as List? ?? const [])
        .map((item) => PostComment.fromJson(item as Map<String, dynamic>)).toList();
    final reply = await showModalBottomSheet<PostComment>(
      context: context,
      builder: (sheet) => SafeArea(
        child: ListView(
          children: [
            for (final comment in comments)
              ListTile(
                title: Text(comment.name),
                subtitle: Text(comment.replyName.isEmpty
                    ? comment.content : '回复 ${comment.replyName}：${comment.content}'),
                trailing: const Icon(Icons.reply),
                onTap: () => Navigator.pop(sheet, comment),
              ),
          ],
        ),
      ),
    );
    if (mounted && reply != null) await _comment(post, reply: reply);
  }

  Future<void> _comment(Post p, {PostComment? reply}) async {
    final app = context.read<AppState>();
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(reply == null ? '评论 ${p.authorName} 的动态' : '回复 ${reply.name}'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 500,
          decoration: const InputDecoration(border: OutlineInputBorder()),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty) return;
    final err = await app.commentOn(p.id, text.trim(), replyTo: reply?.id);
    if (!mounted) return;
    if (err != null) {
      showFToast(context: context,
          title: const Text('评论失败'),
          description: Text(err),
          icon: const Icon(Icons.error_outline));
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final colors = context.theme.colors;
    final posts = app.posts;

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        title: const Text('空间'),
        suffixes: [
          FButton.icon(onPress: () { _compose(); }, child: const Icon(Icons.edit_outlined)),
        ],
      ),
      child: RefreshIndicator(
        onRefresh: () => app.refreshFeed(),
        child: posts.isEmpty
            ? ListView(
                children: [
                  const SizedBox(height: 100),
                  Center(
                    child: Column(
                      children: [
                        Icon(Icons.article_outlined, size: 40, color: colors.mutedForeground),
                        const SizedBox(height: 12),
                        Text('还没有动态',
                            style: context.theme.typography.sm
                                .copyWith(color: colors.mutedForeground)),
                        const SizedBox(height: 4),
                        Text('点右上角发一条，好友都能看到',
                            style: context.theme.typography.xs
                                .copyWith(color: colors.mutedForeground)),
                      ],
                    ),
                  ),
                ],
              )
            : ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                itemCount: posts.length,
                itemBuilder: (ctx, i) => _PostCard(
                  post: posts[i],
                  onLike: () => app.likePost(posts[i]),
                  onComment: () => _comment(posts[i]),
                  onReply: (comment) => _comment(posts[i], reply: comment),
                  onAllComments: () => _allComments(posts[i]),
                  onDelete: () async {
                    await app.deletePost(posts[i].id);
                  },
                ),
              ),
      ),
    );
  }
}

class _PostCard extends StatelessWidget {
  final Post post;
  final VoidCallback onLike;
  final VoidCallback onComment;
  final Future<void> Function() onDelete;
  final void Function(PostComment) onReply;
  final VoidCallback onAllComments;

  const _PostCard({
    required this.post,
    required this.onLike,
    required this.onComment,
    required this.onReply,
    required this.onAllComments,
    required this.onDelete,
  });

  String _time(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final diff = now.difference(d);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    if (diff.inDays < 7) return '${diff.inDays} 天前';
    return '${d.month}/${d.day}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final app = context.read<AppState>();
    final token = app.token;
    final deviceId = app.device?.deviceId ?? '';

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
              FAvatar.raw(
                size: 34,
                child: Text(post.authorName.isNotEmpty ? post.authorName[0] : '?'),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(post.authorName, style: context.theme.typography.sm),
                    Text(_time(post.createdAt),
                        style: context.theme.typography.xs
                            .copyWith(color: colors.mutedForeground, fontSize: 10)),
                  ],
                ),
              ),
              if (post.visibility == 2)
                Icon(Icons.lock_outline, size: 14, color: colors.mutedForeground),
              if (post.mine)
                PopupMenuButton<String>(
                  icon: Icon(Icons.more_horiz, size: 18, color: colors.mutedForeground),
                  onSelected: (v) { if (v == 'delete') onDelete(); },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ),
            ],
          ),
          if (post.content.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(post.content, style: context.theme.typography.sm.copyWith(height: 1.5)),
          ],
          if (post.images.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final fid in post.images)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network(
                      '${Config.httpBase}/api/files/$fid',
                      headers: {
                        if (token != null) 'Authorization': 'Bearer $token',
                        if (deviceId.isNotEmpty) 'X-Device-Id': deviceId,
                      },
                      width: 96,
                      height: 96,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        width: 96,
                        height: 96,
                        color: colors.muted,
                        child: const Icon(Icons.broken_image_outlined, size: 20),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              InkWell(
                onTap: onLike,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    children: [
                      Icon(
                        post.liked ? Icons.favorite : Icons.favorite_border,
                        size: 16,
                        color: post.liked ? Colors.red : colors.mutedForeground,
                      ),
                      const SizedBox(width: 4),
                      Text('${post.likeCount}',
                          style: context.theme.typography.xs
                              .copyWith(color: colors.mutedForeground)),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              InkWell(
                onTap: onComment,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    children: [
                      Icon(Icons.chat_bubble_outline,
                          size: 15, color: colors.mutedForeground),
                      const SizedBox(width: 4),
                      Text('${post.commentCount}',
                          style: context.theme.typography.xs
                              .copyWith(color: colors.mutedForeground)),
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (post.comments.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors.background,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final c in post.comments)
                    InkWell(
                      onTap: () => onReply(c),
                      child: Padding(
                       padding: const EdgeInsets.symmetric(vertical: 4),
                       child: RichText(
                        text: TextSpan(
                          style: context.theme.typography.xs
                              .copyWith(color: colors.foreground),
                          children: [
                            TextSpan(
                              text: c.replyTo == null ? '${c.name}：' : '${c.name} 回复 ${c.replyName.isEmpty ? '已删除评论' : c.replyName}：',
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            TextSpan(text: c.content),
                          ],
                        ),
                       ),
                      ),
                    ),
                  if (post.commentCount > post.comments.length)
                    TextButton(
                      onPressed: onAllComments,
                      child: Text('查看全部 ${post.commentCount} 条评论'),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
