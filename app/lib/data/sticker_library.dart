import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'db.dart';
import 'media.dart';
import 'sticker.dart';
import 'sticker_import.dart';

/// 表情库服务：管文件目录、导入、去重、备份。
///
/// 目录按账号隔离：`<app-support>/stickers/<accountKey>/`，和消息库
/// （`loom-<accountKey>.db`）同一套账号隔离原则 —— 切服务器/账号不串库。
class StickerLibrary {
  final LocalDb db;
  final String accountKey;

  StickerLibrary({required this.db, required this.accountKey});

  /// 表情图片目录（不存在就建）。
  Future<Directory> directory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'stickers', accountKey));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 表情图片的绝对路径。
  Future<File> fileFor(Sticker s) async {
    final dir = await directory();
    return File(p.join(dir.path, s.file));
  }

  // ─── 导入 ──────────────────────────────────────────────

  /// 从一组本地图片文件路径导入表情。
  ///
  /// [paths] 是用户选中的文件（文件夹导入时由上层先扫描）。[indexJson]
  /// 可选，是同目录 `index.json` 的原始文本；无则按文件名主干当默认名。
  ///
  /// 去重：同库内相同 MD5 只保留一条，重复导入跳过并计入 [StickerImportReport.duplicated]。
  /// 重名：显示名撞了加确定编号后缀 `name (2)`。
  Future<StickerImportReport> importFiles(
    List<String> paths, {
    String? indexJson,
  }) async {
    final report = StickerImportReport();
    final entries = indexJson == null ? const <StickerIndexEntry>[] : parseStickerIndex(indexJson);
    final dir = await directory();
    final taken = (await db.stickers()).map((s) => s.name).toSet();

    for (final path in paths) {
      final src = File(path);
      try {
        if (!await src.exists()) {
          report.skipped++;
          report.failures.add((p.basename(path), '文件不存在'));
          continue;
        }
        final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
        if (!kStickerImageExts.contains(ext)) {
          report.skipped++;
          report.failures.add((p.basename(path), '不支持的格式'));
          continue;
        }
        final md5 = await _md5Of(src);
        if (md5 == null) {
          report.failed++;
          report.failures.add((p.basename(path), '读文件失败'));
          continue;
        }
        final existing = await db.stickerByMd5(md5);
        if (existing != null) {
          report.duplicated++;
          continue;
        }

        final indexEntry = matchStickerIndex(entries, p.basename(path));
        final baseName = indexEntry?.name.isNotEmpty == true
            ? indexEntry!.name
            : stickerNameFromFilename(p.basename(path));
        final name = stickerRenamed(baseName, taken);
        taken.add(name);

        final target = File(p.join(dir.path, '$md5.$ext'));
        await src.copy(target.path);

        final size = await target.length();
        final (w, h) = ext == 'png' || ext == 'jpeg' || ext == 'jpg'
            ? await Media.imageSize(target.path)
            : (0, 0);

        final id = await db.insertSticker(Sticker(
          md5: md5,
          name: name,
          desc: indexEntry?.desc ?? '',
          note: indexEntry?.note ?? '',
          source: indexEntry?.source ?? '',
          file: p.basename(target.path),
          size: size,
          mediaType: stickerMediaTypeOf(ext),
          width: w,
          height: h,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ));
        if (id == null) {
          // md5 撞了（并发导入极小概率），删掉刚复制的文件避免孤儿文件。
          if (await target.exists()) await target.delete();
          report.duplicated++;
        } else {
          report.imported++;
        }
      } catch (e) {
        report.failed++;
        report.failures.add((p.basename(path), '$e'));
      }
    }
    return report;
  }

  /// 把收到的一张图片（本地缓存文件）收藏进表情库。
  ///
  /// [name]/[desc]/[source] 可选；md5 已存在时不覆盖本地资料，返回已有条目。
  Future<Sticker?> addFromFile(
    String sourcePath, {
    String name = '',
    String desc = '',
    String source = '',
  }) async {
    final src = File(sourcePath);
    if (!await src.exists()) return null;
    final ext = p.extension(sourcePath).replaceFirst('.', '').toLowerCase();
    if (!kStickerImageExts.contains(ext)) return null;
    final md5 = await _md5Of(src);
    if (md5 == null) return null;

    final existing = await db.stickerByMd5(md5);
    if (existing != null) return existing;

    final dir = await directory();
    final target = File(p.join(dir.path, '$md5.$ext'));
    await src.copy(target.path);
    final size = await target.length();

    final id = await db.insertSticker(Sticker(
      md5: md5,
      name: name.isNotEmpty ? name : stickerNameFromFilename(p.basename(sourcePath)),
      desc: desc,
      source: source,
      file: p.basename(target.path),
      size: size,
      mediaType: stickerMediaTypeOf(ext),
      createdAt: DateTime.now().millisecondsSinceEpoch,
    ));
    if (id == null) {
      if (await target.exists()) await target.delete();
      return existing;
    }
    final rows = await db.stickerByMd5(md5);
    return rows;
  }

  /// 删除一条表情：先删文件再删记录。文件删不掉（正在被读）不阻塞记录删除。
  Future<void> delete(Sticker s) async {
    await db.deleteSticker(s.id);
    try {
      final f = await fileFor(s);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// 清空表情库：删记录 + 删目录，不碰聊天消息或服务端附件。
  Future<void> clearAll() async {
    await db.clearStickers();
    try {
      final dir = await directory();
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  // ─── 备份 ──────────────────────────────────────────────

  /// 导出 ZIP：包含全部图片 + 一个 `index.json`（完整元数据）。
  ///
  /// 返回导出的临时文件；调用方负责分享/保存。空库返回 null。
  Future<File?> exportZip() async {
    final stickers = await db.stickers();
    if (stickers.isEmpty) return null;

    final archive = Archive();
    final dir = await directory();

    final index = stickers.map((s) {
      return {
        // 归档内图片统一放在 images/ 下，索引用同一路径，保证能对上。
        'file': 'images/${s.file}',
        'name': s.name,
        'desc': s.desc,
        'note': s.note,
        'source': s.source,
        'favorite': s.favorite,
        'md5': s.md5,
        'media_type': s.mediaType,
      };
    }).toList();
    final indexBytes = utf8.encode(const JsonEncoder.withIndent('  ').convert(index));
    archive.addFile(ArchiveFile('index.json', indexBytes.length, indexBytes));

    for (final s in stickers) {
      final f = await fileFor(s);
      if (!await f.exists()) continue;
      final bytes = await f.readAsBytes();
      archive.addFile(ArchiveFile('images/${s.file}', bytes.length, bytes));
    }

    final out = File(p.join(dir.parent.path,
        'loom-stickers-${DateTime.now().millisecondsSinceEpoch}.zip'));
    await out.writeAsBytes(ZipEncoder().encode(archive) ?? const []);
    return out;
  }

  Future<String?> _md5Of(File f) async {
    try {
      final len = await f.length();
      if (len > 32 * 1024 * 1024) return null;
      final digest = await md5.bind(f.openRead()).first;
      return digest.toString();
    } catch (_) {
      return null;
    }
  }
}
