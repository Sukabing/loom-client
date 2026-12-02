import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../data/media.dart';
import '../data/sticker.dart';
import '../data/sticker_import.dart';
import '../data/sticker_market.dart';
import '../state/app_state.dart';

/// 表情面板：在聊天输入区点表情按钮弹出。点一下立即发送，长按/右键管理。
class StickerPanel extends StatefulWidget {
  const StickerPanel({super.key, this.onPick, this.manage = false});

  /// 点某个表情时回调（由聊天页负责发消息）。null 表示只浏览不发送。
  final void Function(Sticker sticker)? onPick;
  final bool manage;

  @override
  State<StickerPanel> createState() => _StickerPanelState();
}

class _StickerPanelState extends State<StickerPanel> {
  List<Sticker> _stickers = const [];
  bool _favoritesOnly = false;
  bool _loading = true;
  bool _importing = false;
  bool _showMarket = false;
  Future<List<MarketPack>>? _catalog;
  List<Sticker> _all = const [];

  /// 全库统计（不受「收藏」筛选影响）。
  int _totalCount = 0;
  int _totalBytes = 0;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final app = context.read<AppState>();
    final all = await app.loadStickers();
    if (!mounted) return;
    setState(() {
      _stickers = _favoritesOnly ? all.where((s) => s.favorite).toList() : all;
      _all = all;
      _totalCount = all.length;
      _totalBytes = all.fold<int>(0, (sum, s) => sum + s.size);
      _loading = false;
    });
  }

  Future<void> _openManager() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('管理表情包')),
        body: const SafeArea(child: StickerPanel(manage: true)),
      ),
    ));
    if (mounted) await _reload();
  }

  Future<void> _downloadPack(MarketPack pack) async {
    final app = context.read<AppState>();
    final library = app.stickerLibrary;
    if (library == null || _importing) return;
    setState(() => _importing = true);
    try {
      final report = await StickerMarket.install(
        pack,
        library,
        isCurrent: () => identical(app.stickerLibrary, library),
      );
      if (!mounted) return;
      await _reload();
      if (mounted) _showReport(report);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(error is FormatException ? error.message : '下载失败，请重试'),
      ));
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _removePack(MarketPack pack, List<Sticker> stickers) async {
    final app = context.read<AppState>();
    final library = app.stickerLibrary;
    if (_importing || library == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('移除「${pack.name}」？'),
        content: Text('将移除从这个表情包下载的 ${stickers.length} 张本地表情。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('移除')),
        ],
      ),
    );
    if (!mounted || confirmed != true || !identical(app.stickerLibrary, library) || _importing) return;
    setState(() => _importing = true);
    try {
      for (final sticker in stickers) {
        if (!identical(app.stickerLibrary, library)) break;
        await library.delete(sticker);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('移除失败，请重试')),
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
      if (mounted) await _reload();
    }
  }

  Widget _marketList() {
    return FutureBuilder(
      future: _catalog,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: TextButton(
            onPressed: () => setState(() => _catalog = StickerMarket.catalog()),
            child: const Text('加载失败，重试'),
          ));
        }
        final packs = snapshot.data;
        if (packs == null) return const Center(child: CircularProgressIndicator());
        if (packs.isEmpty) return const Center(child: Text('暂无可下载的表情包'));
        return ListView.builder(
          itemCount: packs.length,
          itemBuilder: (context, i) {
            final pack = packs[i];
            final installed = _all.where((sticker) => sticker.source == StickerMarket.sourceOf(pack)).toList();
            return ListTile(
              title: Text(pack.name),
              subtitle: Text(pack.description, maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: Wrap(
                children: [
                  IconButton(
                    tooltip: '下载 ${pack.name}',
                    onPressed: _importing ? null : () => _downloadPack(pack),
                    icon: const Icon(Icons.download_outlined),
                  ),
                  if (installed.isNotEmpty)
                    IconButton(
                      tooltip: '移除 ${pack.name}',
                      onPressed: _importing ? null : () => _removePack(pack, installed),
                      icon: const Icon(Icons.delete_outline),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<File> _stickerFile(Sticker s) async {
    final lib = context.read<AppState>().stickerLibrary;
    if (lib == null) return File('');
    return lib.fileFor(s);
  }

  Future<void> _import() async {
    final app = context.read<AppState>();
    setState(() => _importing = true);
    try {
      // 桌面先试目录选择；不支持时回退到多选图片。
      final dir = await FilePicker.platform.getDirectoryPath();
      List<String> paths;
      String? indexJson;
      if (dir != null && dir.isNotEmpty) {
        final d = Directory(dir);
        paths = d
            .listSync()
            .whereType<File>()
            .where((f) {
              final dot = f.path.lastIndexOf('.');
              final ext = dot < 0 ? '' : f.path.substring(dot + 1).toLowerCase();
              return kStickerImageExts.contains(ext);
            })
            .map((f) => f.path)
            .toList();
        final idx = File('$dir/index.json');
        if (await idx.exists()) indexJson = await idx.readAsString();
      } else {
        final picked = await FilePicker.platform.pickFiles(
          allowMultiple: true,
          type: FileType.custom,
          allowedExtensions: kStickerImageExts,
        );
        paths = (picked?.files ?? [])
            .map((f) => f.path ?? '')
            .where((p) => p.isNotEmpty)
            .toList();
      }

      if (paths.isEmpty) return;
      final report = await app.importStickers(paths, indexJson: indexJson);
      await _reload();
      if (!mounted) return;
      _showReport(report);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _showReport(StickerImportReport report) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入结果'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('成功 ${report.imported} ｜ 重复 ${report.duplicated} ｜ '
                '跳过 ${report.skipped} ｜ 失败 ${report.failed}'),
            if (report.failures.isNotEmpty) ...[
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: ListView(
                  shrinkWrap: true,
                  children: report.failures
                      .map((f) => Text('• ${f.$1}：${f.$2}',
                          style: const TextStyle(fontSize: 12)))
                      .toList(),
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  void _onLongPress(Sticker s) {
    final app = context.read<AppState>();
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.onPick != null) ListTile(
              leading: const Icon(Icons.send_outlined),
              title: const Text('发送'),
              onTap: () {
                Navigator.pop(ctx);
                widget.onPick?.call(s);
              },
            ),
            ListTile(
              leading: Icon(s.favorite ? Icons.star : Icons.star_border),
              title: Text(s.favorite ? '取消收藏' : '收藏'),
              onTap: () {
                Navigator.pop(ctx);
                app.toggleStickerFavorite(s);
                _reload();
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('改名'),
              onTap: () {
                Navigator.pop(ctx);
                _rename(s);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除'),
              onTap: () async {
                Navigator.pop(ctx);
                await app.removeSticker(s);
                _reload();
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _rename(Sticker s) async {
    final ctrl = TextEditingController(text: s.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('改名'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '表情名'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    if (!mounted) return;
    await context.read<AppState>().renameSticker(s, name);
    _reload();
  }

  /// 导出 ZIP 备份（图片 + 完整 index.json）。
  ///
  /// Android 走系统分享面板，桌面走「保存到文件」选择器；取消/失败给明确提示。
  Future<void> _export() async {
    final app = context.read<AppState>();
    final file = await app.exportStickersZip();
    if (!mounted) return;
    if (file == null) {
      showFToast(context: context, title: const Text('表情库为空，无需导出'));
      return;
    }
    try {
      if (Platform.isAndroid) {
        await _shareZip(file);
      } else {
        await _saveZip(file);
      }
    } catch (e) {
      if (mounted) {
        showFToast(
          context: context,
          title: const Text('导出失败'),
          description: Text('$e'),
          icon: const Icon(Icons.error_outline),
        );
      }
    }
  }

  Future<void> _shareZip(File file) async {
    final result = await Share.shareXFiles(
      [XFile(file.path)],
      subject: 'Loom 表情库备份',
      text: 'Loom 表情库备份',
    );
    if (!mounted) return;
    // dismissed 是用户主动关闭分享面板，不算失败；unavailable 才是真不支持。
    if (result.status == ShareResultStatus.unavailable) {
      showFToast(context: context, title: const Text('当前设备不支持系统分享'));
    }
  }

  Future<void> _saveZip(File file) async {
    final name = file.uri.pathSegments.isEmpty ? 'loom-stickers.zip' : file.uri.pathSegments.last;
    final target = await FilePicker.platform.saveFile(
      dialogTitle: '导出表情库',
      fileName: name,
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (target == null) return; // 用户取消，静默
    await file.copy(target);
    if (!mounted) return;
    showFToast(context: context, title: Text('已导出到 $target'));
  }

  /// 清空表情库：二次确认，不碰聊天消息或服务端附件。
  Future<void> _clearAll() async {
    final app = context.read<AppState>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空表情库？'),
        content: const Text('将删除本地全部表情和文件（不影响聊天记录和服务器附件），此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await app.clearStickers();
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;

    if (widget.manage && _showMarket) {
      return Column(
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _importing ? null : () => setState(() => _showMarket = false),
              child: const Text('返回本地表情库'),
            ),
          ),
          if (_importing) const LinearProgressIndicator(),
          Expanded(child: _marketList()),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.manage)
          ListTile(
            leading: const Icon(Icons.cloud_download_outlined),
            title: const Text('浏览在线表情包'),
            enabled: !_importing,
            onTap: () => setState(() {
              _catalog ??= StickerMarket.catalog();
              _showMarket = true;
            }),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('全部')),
                  ButtonSegment(value: true, label: Text('收藏')),
                ],
                selected: {_favoritesOnly},
                onSelectionChanged: (v) {
                  setState(() => _favoritesOnly = v.first);
                  _reload();
                },
                showSelectedIcon: false,
              ),
              const Spacer(),
              if (!widget.manage) TextButton(
                onPressed: _openManager,
                child: const Text('管理表情包'),
              ),
              if (widget.manage) Text(
                '$_totalCount 个 · ${Media.humanSize(_totalBytes)}',
                style: context.theme.typography.xs
                    .copyWith(color: colors.mutedForeground),
              ),
            ],
          ),
        ),
        if (widget.manage)
          Wrap(
            children: [
              TextButton.icon(
                onPressed: _importing ? null : _import,
                icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
                label: const Text('导入'),
              ),
              IconButton(
                tooltip: '导出表情库',
                onPressed: _importing || _totalCount == 0 ? null : _export,
                icon: const Icon(Icons.file_download_outlined, size: 18),
              ),
              IconButton(
                tooltip: '清空表情库',
                onPressed: _importing || _totalCount == 0 ? null : _clearAll,
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
              ),
            ],
          ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_stickers.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.sentiment_satisfied_alt_outlined,
                    size: 36, color: colors.mutedForeground),
                const SizedBox(height: 8),
                Text(widget.manage ? '还没有表情，可导入文件夹或在线下载' : '打开管理表情包以导入或下载',
                    style: context.theme.typography.sm
                        .copyWith(color: colors.mutedForeground)),
              ],
            ),
          )
        else
          Flexible(
            child: GridView.builder(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 4,
                mainAxisSpacing: 6,
                crossAxisSpacing: 6,
              ),
              itemCount: _stickers.length,
              itemBuilder: (ctx, i) {
                final s = _stickers[i];
                return GestureDetector(
                  onTap: () => widget.onPick?.call(s),
                  onLongPress: () => _onLongPress(s),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: FutureBuilder<File>(
                      future: _stickerFile(s),
                      builder: (ctx, snap) {
                        final f = snap.data;
                        if (f == null || !f.existsSync()) {
                          return ColoredBox(
                            color: colors.secondary,
                            child: const Icon(Icons.broken_image_outlined),
                          );
                        }
                        return Image.file(
                          f,
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => ColoredBox(
                            color: colors.secondary,
                            child: const Icon(Icons.broken_image_outlined),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
