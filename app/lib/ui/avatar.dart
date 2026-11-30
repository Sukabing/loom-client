import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/config.dart';
import '../state/app_state.dart';

/// 圆形头像。
///
/// 有 `fileId` 就带鉴权头去拉图，没有就用显示名首字兜底。
/// 头像走的是和聊天图片同一条下载通道（`/api/files/{id}` + Bearer + X-Device-Id），
/// 所以这里必须自己带 header —— 服务端不认匿名请求。
class UserAvatar extends StatelessWidget {
  const UserAvatar({
    super.key,
    required this.size,
    required this.name,
    this.fileId = '',
    this.icon,
  });

  /// 直径（逻辑像素）。
  final double size;

  /// 兜底用的名字：取第一个字。
  final String name;

  /// 头像 file_id；空表示没有。
  final String fileId;

  /// 有图标时优先用图标（群、系统会话），不用名字首字。
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final app = context.read<AppState>();
    final token = app.token;
    final deviceId = app.device?.deviceId ?? '';

    Widget fallback(IconData? broken) => Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.secondary,
            shape: BoxShape.circle,
            border: Border.all(color: colors.border),
          ),
          child: icon != null || broken != null
              ? Icon(icon ?? broken, size: size * 0.42, color: colors.mutedForeground)
              : Text(
                  name.isNotEmpty ? name.characters.first : '?',
                  style: TextStyle(
                    fontSize: size * 0.4,
                    fontWeight: FontWeight.w600,
                    color: colors.secondaryForeground,
                  ),
                ),
        );

    if (fileId.isEmpty) return fallback(null);

    return ClipOval(
      child: Image.network(
        '${Config.httpBase}/api/files/$fileId',
        width: size,
        height: size,
        fit: BoxFit.cover,
        headers: {
          if (token != null) 'Authorization': 'Bearer $token',
          if (deviceId.isNotEmpty) 'X-Device-Id': deviceId,
        },
        errorBuilder: (_, __, ___) => fallback(Icons.broken_image_outlined),
        loadingBuilder: (ctx, child, progress) => progress == null ? child : fallback(null),
      ),
    );
  }
}
