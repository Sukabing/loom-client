import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../data/presence.dart';

/// 聊天页头部标题：名字 + 一行副标题（短码 / 群号 / 在线状态）。
///
/// 单独抽成组件是为了让「群聊不显示在线状态」「三种状态文案」能直接测，
/// 不用为了看一行小字去搭整个聊天页（消息列表、输入框、长连接）。
///
/// [presence] 为 null 表示这个会话不展示在线状态（群聊、或没有 peer uid）。
class ChatHeaderTitle extends StatelessWidget {
  const ChatHeaderTitle({
    super.key,
    required this.title,
    this.subtitle = '',
    this.presence,
    this.chatStatus = '',
    this.onTap,
  });

  final String title;
  final String subtitle;
  final PeerPresence? presence;
  final String chatStatus;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final typography = context.theme.typography;
    final status = presence;
    final hasSubtitle = subtitle.isNotEmpty;
    final hasChatStatus = chatStatus.isNotEmpty;
    final subtitleStyle =
        typography.xs.copyWith(color: colors.mutedForeground);

    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (hasSubtitle || status != null || hasChatStatus)
            Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (hasSubtitle)
                  Flexible(
                    child: Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: subtitleStyle,
                    ),
                  ),
                if (hasSubtitle && hasChatStatus)
                  Text(' · ', style: subtitleStyle),
                if (hasChatStatus)
                  Flexible(
                    child: Text(
                      chatStatus,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: subtitleStyle,
                    ),
                  ),
                if ((hasSubtitle || hasChatStatus) && status != null)
                  Text(' · ', style: subtitleStyle),
                if (status != null) ...[
                  _PresenceDot(presence: status),
                  const SizedBox(width: 4),
                  Text(
                    status.label,
                    style: typography.xs.copyWith(
                      color: status == PeerPresence.online
                          ? const Color(0xFF15803D)
                          : colors.mutedForeground,
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

class _PresenceDot extends StatelessWidget {
  const _PresenceDot({required this.presence});

  final PeerPresence presence;

  @override
  Widget build(BuildContext context) {
    final color = switch (presence) {
      PeerPresence.online => const Color(0xFF15803D),
      PeerPresence.offline => context.theme.colors.mutedForeground,
      PeerPresence.unknown => context.theme.colors.mutedForeground.withValues(alpha: 0.5),
    };
    return Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}
