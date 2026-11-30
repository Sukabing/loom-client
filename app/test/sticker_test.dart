import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/sticker.dart';
import 'package:loom/data/sticker_import.dart';

/// 表情库的纯逻辑回归：content 拼装/解析、去重命名、index.json 解析、显示来源。
///
/// 全部不依赖网络和文件系统，直接测纯函数。
void main() {
  group('buildImageContent / parseStickerMeta', () {
    test('普通图片 content 不带 sticker 字段', () {
      final c = buildImageContent(
        fileId: 'f_0123456789abcdef',
        name: 'pic.png',
        size: 123,
        width: 320,
        height: 240,
      );
      expect(c.contains('"sticker"'), isFalse);
      expect(c, contains('"file_id":"f_0123456789abcdef"'));
    });

    test('表情 content 带 sticker/sticker_name/sticker_desc，不带 note', () {
      const meta = StickerMeta(isSticker: true, name: '在听', desc: '侧耳倾听');
      final c = buildImageContent(
        fileId: 'f_0123456789abcdef',
        name: '在听.gif',
        stickerMeta: meta,
      );
      expect(c, contains('"sticker":true'));
      expect(c, contains('"sticker_name":"在听"'));
      expect(c, contains('"sticker_desc":"侧耳倾听"'));
      // 备注绝不默认发出。
      expect(c.contains('note'), isFalse);
    });

    test('parseStickerMeta 能解析表情、普通图/非法 content 返回 none', () {
      const c = '{"file_id":"f_1","sticker":true,"sticker_name":"在听","sticker_desc":"d"}';
      final meta = parseStickerMeta(c);
      expect(meta.isSticker, isTrue);
      expect(meta.name, '在听');
      expect(meta.desc, 'd');

      expect(parseStickerMeta('{"file_id":"f_1"}').isSticker, isFalse);
      expect(parseStickerMeta('plain text').isSticker, isFalse);
      expect(parseStickerMeta('').isSticker, isFalse);
    });
  });

  group('parseImageSize', () {
    test('解析宽高', () {
      expect(parseImageSize('{"width":320,"height":240}'), (width: 320, height: 240));
      expect(parseImageSize('{"file_id":"f"}'), (width: 0, height: 0));
      expect(parseImageSize('nope'), (width: 0, height: 0));
    });
  });

  group('resolveStickerDisplay（三档来源）', () {
    const peer = StickerMeta(isSticker: true, name: '对方名', desc: '对方描述');
    const local = Sticker(
      md5: 'm',
      name: '本地名',
      desc: '本地描述',
      file: 'm.gif',
    );

    test('mine：有本地用本地', () {
      final d = resolveStickerDisplay(peer: peer, local: local);
      expect(d.mine.name, '本地名');
      expect(d.mine.desc, '本地描述');
    });

    test('mine：无本地回退到对方字段', () {
      final d = resolveStickerDisplay(peer: peer, local: null);
      expect(d.hasLocal, isFalse);
      expect(d.mine.name, '对方名');
    });

    test('peer：只看对方', () {
      final d = resolveStickerDisplay(peer: peer, local: local);
      expect(d.peer.name, '对方名');
    });

    test('both：本地与对方两组字段分别保留', () {
      final d = resolveStickerDisplay(peer: peer, local: local);
      expect(d.localName, '本地名');
      expect(d.localDesc, '本地描述');
      expect(d.peerName, '对方名');
      expect(d.peerDesc, '对方描述');
    });

    test('both：双方名称/描述不同时各自可辨认（不合并冒充）', () {
      const localOnly = Sticker(md5: 'm', name: '我起的名字', desc: '我的描述', file: 'm.gif');
      final d = resolveStickerDisplay(peer: peer, local: localOnly);
      expect(d.localName, '我起的名字');
      expect(d.peerName, '对方名');
      // 两边都不为空，不能谁覆盖谁。
      expect(d.localName != d.peerName, isTrue);
    });

    test('both：其中一方字段缺失时，空字段保持为空', () {
      const localNoDesc = Sticker(md5: 'm', name: '只有名', desc: '', file: 'm.gif');
      final d = resolveStickerDisplay(peer: peer, local: localNoDesc);
      expect(d.localDesc, isEmpty); // 不拿对方描述补
      expect(d.peerName, '对方名');
    });
  });

  group('stickerNameFromFilename / stickerRenamed', () {
    test('去扩展名', () {
      expect(stickerNameFromFilename('在听.gif'), '在听');
      expect(stickerNameFromFilename('没招了'), '没招了');
      expect(stickerNameFromFilename('a.b.c.png'), 'a.b.c');
    });

    test('重名编号规则确定', () {
      final taken = <String>{'在听'};
      expect(stickerRenamed('在听', taken), '在听 (2)');
      taken.add('在听 (2)');
      expect(stickerRenamed('在听', taken), '在听 (3)');
      expect(stickerRenamed('新名字', taken), '新名字');
    });
  });

  group('parseStickerIndex', () {
    test('数组 + file 字段 + 中文出处', () {
      final entries = parseStickerIndex('''
[
  {"file":"在听.gif","desc":"侧耳倾听","出处":"某群"},
  {"key":"没招了","note":"私下备注"}
]
''');
      expect(entries, hasLength(2));
      expect(entries[0].key, '在听.gif');
      expect(entries[0].desc, '侧耳倾听');
      expect(entries[0].source, '某群');
      expect(entries[1].note, '私下备注');
    });

    test('对象形式：键名当关联键和默认名', () {
      final entries = parseStickerIndex('{"在听.gif":{"desc":"d"}}');
      expect(entries, hasLength(1));
      expect(entries[0].key, '在听.gif');
      expect(entries[0].name, '在听');
      expect(entries[0].desc, 'd');
    });

    test('坏 JSON 返回空列表不抛异常', () {
      expect(parseStickerIndex('{{{bad'), isEmpty);
      expect(parseStickerIndex(''), isEmpty);
    });
  });

  group('matchStickerIndex', () {
    final entries = parseStickerIndex(
        '[{"file":"在听.gif","desc":"精确"},{"key":"别的","desc":"无关"}]');

    test('file 精确匹配优先', () {
      final m = matchStickerIndex(entries, '在听.gif');
      expect(m?.desc, '精确');
    });

    test('无精确匹配时按主干匹配', () {
      final m = matchStickerIndex(
          parseStickerIndex('[{"file":"在听.gif","desc":"精确"}]'), '在听.png');
      expect(m?.desc, '精确');
    });
  });

  group('stickerMediaTypeOf', () {
    test('常见扩展名映射', () {
      expect(stickerMediaTypeOf('png'), 'image/png');
      expect(stickerMediaTypeOf('gif'), 'image/gif');
      expect(stickerMediaTypeOf('webp'), 'image/webp');
      expect(stickerMediaTypeOf('jpg'), 'image/jpeg');
      expect(stickerMediaTypeOf('zip'), 'application/octet-stream');
    });
  });
}
