import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'sticker.dart';
import 'sticker_import.dart';
import 'sticker_library.dart';

typedef MarketPack = ({
  String id,
  String name,
  String description,
  Uri url,
  String sha,
});

class StickerMarket {
  static const _sources = [
    'https://raw.githubusercontent.com/yyh-001/dsh-meme-packs/main/catalog.json',
    'https://cdn.jsdelivr.net/gh/yyh-001/dsh-meme-packs@main/catalog.json',
  ];
  static final _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 25),
    ),
  );
  static const _packLimit = 200 * 1024 * 1024;
  static const _imageLimit = 8 * 1024 * 1024;
  static final _validId = RegExp(r'^[a-zA-Z0-9_-]{1,100}$');
  static final _validSha = RegExp(r'^[0-9a-fA-F]{64}$');

  static String sourceOf(MarketPack pack) => 'market:${pack.id}';

  static Future<List<MarketPack>> catalog() async {
    for (final source in _sources) {
      try {
        final body = jsonDecode(
          utf8.decode(await _fetch(Uri.parse(source), 2 * 1024 * 1024)),
        );
        final entries = body is List
            ? body
            : body is Map
            ? body['packs']
            : null;
        if (entries is! List) continue;
        final packs = <MarketPack>[];
        final seen = <String>{};
        for (final entry in entries.whereType<Map>()) {
          final id = entry['id'];
          final name = entry['name'];
          final sha = entry['sha256'];
          final url = Uri.tryParse(entry['archiveUrl']?.toString() ?? '');
          if (id is! String ||
              !_validId.hasMatch(id) ||
              name is! String ||
              sha is! String ||
              !_validSha.hasMatch(sha) ||
              url == null ||
              url.scheme != 'https' ||
              url.host.isEmpty ||
              !seen.add(id)) {
            continue;
          }
          packs.add((
            id: id,
            name: name,
            description: entry['description']?.toString() ?? '',
            url: url,
            sha: sha.toLowerCase(),
          ));
        }
        return packs;
      } on Exception {
        // A second source is available if the first cannot be fetched or parsed.
      }
    }
    throw const FormatException('在线目录加载失败，请重试');
  }

  static Future<StickerImportReport> install(
    MarketPack pack,
    StickerLibrary library, {
    required bool Function() isCurrent,
  }) async {
    final stage = await Directory.systemTemp.createTemp('loom-stickers-');
    try {
      final bytes = await _fetch(pack.url, _packLimit);
      final extracted = await compute(_unpack, (
        pack: pack,
        bytes: bytes,
        stage: stage.path,
      ));
      if (!isCurrent()) throw const FormatException('账号已切换，请重新下载');
      return await library.importFiles(
        extracted.paths,
        indexJson: extracted.index,
      );
    } finally {
      await stage.delete(recursive: true);
    }
  }

  static Future<({List<String> paths, String index})> _unpack(
    ({MarketPack pack, Uint8List bytes, String stage}) task,
  ) async {
    if (sha256.convert(task.bytes).toString() != task.pack.sha) {
      throw const FormatException('表情包校验失败');
    }
    final zip = ZipDecoder().decodeBytes(task.bytes);
    final manifest = zip.findFile('manifest.json');
    if (manifest == null || !manifest.isFile || manifest.size > 64 * 1024) {
      throw const FormatException('表情包缺少可读取的清单');
    }
    final meta = jsonDecode(utf8.decode(manifest.content as List<int>));
    if (meta is! Map || meta['id'] != task.pack.id) {
      throw const FormatException('表情包清单与目录不符');
    }

    var total = 0;
    final paths = <String>[];
    final index = <Map<String, String>>[];
    for (final entry in zip.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          !entry.name.startsWith('memes/')) {
        continue;
      }
      final originalName = entry.name.split('/').last;
      final ext = p.extension(originalName).toLowerCase();
      if (ext.isEmpty || !kStickerImageExts.contains(ext.substring(1))) {
        continue;
      }
      if (entry.size <= 0 || entry.size > _imageLimit) continue;
      total += entry.size;
      if (total > _packLimit || paths.length >= 2000) {
        throw const FormatException('表情包超过大小限制');
      }
      final filename = 'sticker-${paths.length}$ext';
      final path = p.join(task.stage, filename);
      await File(path).writeAsBytes(entry.content as List<int>);
      paths.add(path);
      index.add({
        'file': filename,
        'name': stickerNameFromFilename(originalName),
        'source': sourceOf(task.pack),
      });
    }
    if (paths.isEmpty) throw const FormatException('表情包无可导入图片');
    return (paths: paths, index: jsonEncode(index));
  }

  static Future<Uint8List> _fetch(Uri url, int limit) async {
    final cancel = CancelToken();
    final result = await _http.get<ResponseBody>(
      url.toString(),
      cancelToken: cancel,
      options: Options(responseType: ResponseType.stream),
    );
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in result.data!.stream) {
      if (bytes.length + chunk.length > limit) {
        cancel.cancel();
        throw const FormatException('下载超过大小限制');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }
}
