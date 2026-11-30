import 'dart:io';

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/chat_image_cache.dart';
import '../state/app_state.dart';

/// 聊天内联图片。
///
/// 缩略图按消息里的宽高先占位，图片加载完成后不会把列表顶来顶去；
/// 点开才用原图，关闭后回到原消息位置（列表本身不重建）。
class ChatImageView extends StatefulWidget {
  const ChatImageView({
    super.key,
    required this.fileId,
    required this.width,
    required this.height,
    this.caption = '',
    this.mine = false,
    this.sent = true,
  });

  final String fileId;
  final int width;
  final int height;
  final String caption;
  final bool mine;

  /// 消息还在发送 / 发送失败时只在占位图上叠状态。
  final bool sent;

  /// 列表里的展示尺寸：保持比例，最长边受限，太小的图不放大。
  static Size displaySize(int width, int height, {double maxWidth = 240, double maxHeight = 320}) {
    if (width <= 0 || height <= 0) return const Size(200, 150);
    final ratio = width / height;
    double w;
    double h;
    if (ratio >= 1) {
      w = maxWidth;
      h = w / ratio;
    } else {
      h = maxHeight;
      w = h * ratio;
    }
    // 小图按原尺寸显示，别糊成一片；但要有下限，免得窄条形太小点不中。
    w = w.clamp(72.0, maxWidth);
    h = h.clamp(72.0, maxHeight);
    return Size(w, h);
  }

  @override
  State<ChatImageView> createState() => _ChatImageViewState();
}

class _ChatImageViewState extends State<ChatImageView> {
  Future<ChatImageResult>? _future;
  int? _accountId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant ChatImageView oldWidget) {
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

  void _retry() {
    setState(_load);
  }

  void _open(ChatImageResult result) {
    final file = result.file;
    if (file == null) return;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatImageViewerPage(file: file, caption: widget.caption),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 换账号时列表可能复用同一个 widget，旧 future 会指向上一个账号的缓存。
    final accountId = context.select<AppState, int>((s) => s.me?.uid ?? 0);
    if (accountId != _accountId) _load();

    final size = ChatImageView.displaySize(widget.width, widget.height);
    final future = _future;
    if (future == null) return SizedBox(width: size.width, height: size.height);

    return FutureBuilder<ChatImageResult>(
      future: future,
      builder: (context, snapshot) {
        final result = snapshot.data;
        final loading = snapshot.connectionState != ConnectionState.done;
        final Widget image;
        if (loading) {
          image = _placeholder(size, progress: true);
        } else if (result == null || result.cleaned) {
          image = _cleaned(size);
        } else if (!result.ok) {
          image = _failed(size);
        } else {
          image = ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: GestureDetector(
              onTap: () => _open(result),
              child: Image.file(
                result.file!,
                width: size.width,
                height: size.height,
                fit: BoxFit.cover,
                cacheWidth: (size.width * MediaQuery.devicePixelRatioOf(context)).ceil(),
                errorBuilder: (_, __, ___) => _failed(size),
              ),
            ),
          );
        }

        final showCaption = widget.caption.trim().isNotEmpty;
        final body = Column(
          crossAxisAlignment: widget.mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              children: [
                image,
                if (!widget.sent)
                  Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Center(
                        child: widget.mine
                            ? const Icon(Icons.schedule_send_outlined, color: Colors.white, size: 22)
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ),
              ],
            ),
            if (showCaption)
              Padding(
                padding: const EdgeInsets.only(top: 5, left: 2, right: 2),
                child: Text(
                  widget.caption,
                  style: context.theme.typography.sm.copyWith(
                    color: widget.mine
                        ? context.theme.colors.primaryForeground
                        : context.theme.colors.secondaryForeground,
                  ),
                ),
              ),
          ],
        );

        // 有说明文字时给整条消息一个背景，图片和文字看起来是一体的。
        if (!showCaption) return body;
        return Container(
          constraints: BoxConstraints(maxWidth: size.width + 16),
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
          decoration: BoxDecoration(
            color: widget.mine
                ? context.theme.colors.primary
                : context.theme.colors.secondary,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: image,
              ),
              if (showCaption)
                Padding(
                  padding: const EdgeInsets.only(top: 5, left: 2, right: 2),
                  child: Text(
                    widget.caption,
                    style: context.theme.typography.sm.copyWith(
                      color: widget.mine
                          ? context.theme.colors.primaryForeground
                          : context.theme.colors.secondaryForeground,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _placeholder(Size size, {required bool progress}) => Container(
        width: size.width,
        height: size.height,
        decoration: BoxDecoration(
          color: context.theme.colors.secondary,
          borderRadius: BorderRadius.circular(12),
        ),
        alignment: Alignment.center,
        child: progress
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
      );

  Widget _failed(Size size) => Container(
        width: size.width,
        height: size.height,
        decoration: BoxDecoration(
          color: context.theme.colors.secondary,
          borderRadius: BorderRadius.circular(12),
        ),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.broken_image_outlined,
                color: context.theme.colors.mutedForeground),
            const SizedBox(height: 4),
            TextButton(onPressed: _retry, child: const Text('重试')),
          ],
        ),
      );

  Widget _cleaned(Size size) => Container(
        width: size.width,
        height: size.height,
        decoration: BoxDecoration(
          color: context.theme.colors.secondary,
          borderRadius: BorderRadius.circular(12),
        ),
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.delete_outline, color: context.theme.colors.mutedForeground),
            const SizedBox(height: 4),
            Text(
              '附件已清理',
              style: context.theme.typography.xs
                  .copyWith(color: context.theme.colors.mutedForeground),
            ),
          ],
        ),
      );
}

/// 大图查看：双指/滚轮缩放，点右上角或返回键关闭。
class ChatImageViewerPage extends StatelessWidget {
  const ChatImageViewerPage({super.key, required this.file, this.caption = ''});

  final File file;
  final String caption;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: InteractiveViewer(
                minScale: 1,
                maxScale: 5,
                child: Center(
                  child: Image.file(
                    file,
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 40,
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ),
            if (caption.trim().isNotEmpty)
              Positioned(
                left: 16,
                right: 56,
                bottom: 16,
                child: Text(
                  caption,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
