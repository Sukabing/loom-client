import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/chat_image_cache.dart';
import '../data/media.dart';
import '../data/sticker.dart';
import '../state/app_state.dart';

/// 表情大图页：显示名称与描述，可切换元数据来源（自己 / 对方 / 两者）。
///
/// 不提供「另存为」；聊天里表情保持紧凑小图，用户主动点开才进这里。
class StickerDetailPage extends StatefulWidget {
  const StickerDetailPage({
    super.key,
    required this.fileId,
    required this.peerMeta,
  });

  final String fileId;
  final StickerMeta peerMeta;

  @override
  State<StickerDetailPage> createState() => _StickerDetailPageState();
}

class _StickerDetailPageState extends State<StickerDetailPage> {
  late StickerSourceMode _mode = context.read<AppState>().stickerSourceMode;
  Sticker? _local;

  @override
  void initState() {
    super.initState();
    _resolveLocal();
  }

  Future<void> _resolveLocal() async {
    final app = context.read<AppState>();
    // 本地缓存里已下载的文件，用它的 MD5 去本地表情库查；查不到就用对方字段。
    final future = ChatImageCache.instance.load(
      app.api,
      widget.fileId,
      accountId: app.me?.uid ?? 0,
      token: app.token,
    );
    final result = await future;
    final file = result.file;
    if (file == null) return;
    final md5 = await Media.md5Of(file.path);
    if (md5 == null) return;
    final local = await app.stickerByMd5(md5);
    if (mounted) setState(() => _local = local);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final display = resolveStickerDisplay(
      peer: widget.peerMeta,
      local: _local,
    );

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: FutureBuilder<ChatImageResult>(
                      future: ChatImageCache.instance.load(
                        app.api,
                        widget.fileId,
                        accountId: app.me?.uid ?? 0,
                        token: app.token,
                      ),
                      builder: (context, snap) {
                        final result = snap.data;
                        if (result == null || !result.ok) {
                          return const Center(
                            child: Icon(Icons.broken_image_outlined,
                                color: Colors.white54, size: 40),
                          );
                        }
                        return Center(
                          child: Image.file(
                            result.file!,
                            fit: BoxFit.contain,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.broken_image_outlined,
                              color: Colors.white54,
                              size: 40,
                            ),
                          ),
                        );
                      },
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
                ],
              ),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              decoration: const BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  ..._metadataBlocks(display),
                  const SizedBox(height: 10),
                  // 元数据来源切换：自己 / 对方 / 两者。
                  SegmentedButton<StickerSourceMode>(
                    segments: const [
                      ButtonSegment(
                          value: StickerSourceMode.mine, label: Text('自己的')),
                      ButtonSegment(
                          value: StickerSourceMode.peer, label: Text('对方的')),
                      ButtonSegment(
                          value: StickerSourceMode.both, label: Text('两者')),
                    ],
                    selected: {_mode},
                    onSelectionChanged: (v) => setState(() => _mode = v.first),
                    showSelectedIcon: false,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 按当前来源模式渲染名称 / 描述。
  ///
  ///   · mine / peer：一组；
  ///   · both：本地与对方两组分别展示，各自隐藏空字段，不合并冒充。
  List<Widget> _metadataBlocks(StickerDisplay display) {
    switch (_mode) {
      case StickerSourceMode.mine:
        final m = display.mine;
        return [_fieldBlock(null, m.name, m.desc)];
      case StickerSourceMode.peer:
        return [_fieldBlock(null, display.peerName, display.peerDesc)];
      case StickerSourceMode.both:
        final blocks = <Widget>[
          if (display.hasLocal) _fieldBlock('自己的', display.localName, display.localDesc),
          if (display.peerName.isNotEmpty || display.peerDesc.isNotEmpty)
            _fieldBlock('对方的', display.peerName, display.peerDesc),
        ];
        return blocks;
    }
  }

  /// 一组（标签 + 名称 + 描述）。名称和描述任一为空就隐藏对应行；全空返回空块。
  Widget _fieldBlock(String? label, String name, String desc) {
    if (name.isEmpty && desc.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (label != null)
            Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
          if (name.isNotEmpty)
            Text(
              name,
              style: const TextStyle(
                  color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
            ),
          if (desc.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                desc,
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ),
        ],
      ),
    );
  }
}
