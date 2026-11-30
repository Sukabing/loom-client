import 'package:flutter_test/flutter_test.dart';
import 'package:loom/core/chat_image_cache.dart';
import 'package:loom/ui/chat_image.dart';

void main() {
  group('ChatImageView.displaySize', () {
    test('横图按最大宽度算，比例不变', () {
      final size = ChatImageView.displaySize(1600, 900);
      expect(size.width, 240);
      expect(size.height, closeTo(135, 0.01));
    });

    test('竖图（长截图）按最大高度算', () {
      final size = ChatImageView.displaySize(800, 4000);
      expect(size.height, 320);
      expect(size.width, 72);
    });

    test('方图', () {
      final size = ChatImageView.displaySize(1000, 1000);
      expect(size.width, 240);
      expect(size.height, 240);
    });

    test('缺少宽高时给稳定占位', () {
      final size = ChatImageView.displaySize(0, 0);
      expect(size.width, 200);
      expect(size.height, 150);
    });

    test('极端窄图有下限，点得中', () {
      final size = ChatImageView.displaySize(100, 10000);
      expect(size.width, greaterThanOrEqualTo(72));
      expect(size.height, lessThanOrEqualTo(320));
    });
  });


  group('ChatImageCache 隔离与状态', () {
    test('不同账号的缓存段不同', () {
      expect(ChatImageCache.accountSegment(1), isNot(ChatImageCache.accountSegment(2)));
      expect(ChatImageCache.accountSegment(0), 'anon');
    });

    test('只有 410 算附件已清理', () {
      expect(ChatImageCache.isCleanedStatus(410), isTrue);
      expect(ChatImageCache.isCleanedStatus(404), isFalse);
      expect(ChatImageCache.isCleanedStatus(null), isFalse);
    });
  });
}
