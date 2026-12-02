import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/data/sticker_import.dart';
import 'package:loom/data/sticker_library.dart';
import 'package:loom/data/sticker_market.dart';

class _RecordingLibrary implements StickerLibrary {
  List<StickerIndexEntry> imported = [];

  @override
  Future<StickerImportReport> importFiles(
    List<String> paths, {
    String? indexJson,
  }) async {
    expect(paths, hasLength(1));
    expect(await File(paths.single).readAsBytes(), [1, 2, 3]);
    imported = parseStickerIndex(indexJson!);
    return StickerImportReport()..imported = paths.length;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'validates a market ZIP and imports its images into the existing library',
    () async {
      final manifest = utf8.encode('{"id":"sample"}');
      final archive = Archive()
        ..addFile(ArchiveFile('manifest.json', manifest.length, manifest))
        ..addFile(ArchiveFile('memes/replies/在听.png', 3, [1, 2, 3]))
        ..addFile(ArchiveFile('unrelated.png', 3, [4, 5, 6]));
      final bytes = ZipEncoder().encode(archive)!;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.add(bytes);
        await request.response.close();
      });

      final library = _RecordingLibrary();
      final pack = (
        id: 'sample',
        name: '测试包',
        description: '',
        url: Uri.parse('http://127.0.0.1:${server.port}/pack.zip'),
        sha: sha256.convert(bytes).toString(),
      );
      final report = await StickerMarket.install(
        pack,
        library,
        isCurrent: () => true,
      );
      expect(report.imported, 1);
      expect(library.imported.single.name, '在听');
      expect(library.imported.single.source, 'market:sample');

      final corrupt = (
        id: pack.id,
        name: pack.name,
        description: pack.description,
        url: pack.url,
        sha: '',
      );
      await expectLater(
        StickerMarket.install(corrupt, library, isCurrent: () => true),
        throwsFormatException,
      );
    },
  );
}
