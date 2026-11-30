import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:image_picker/image_picker.dart';

/// 富媒体的客户端侧工具。
///
/// 三件事：算 md5（秒传用）、挑图、压缩。
/// 上传本身在 Api 里，这里只管"上传之前"。
class Media {
  static final _picker = ImagePicker();

  /// 算文件 md5。大文件（>32MB）直接返回 null 跳过秒传——
  /// 哈希整个文件比上传还慢的时候，秒传就没意义了。
  static Future<String?> md5Of(String path) async {
    final f = File(path);
    final len = await f.length();
    if (len > 32 * 1024 * 1024) return null;
    final digest = await crypto.md5.bind(f.openRead()).first;
    return digest.toString();
  }

  /// 挑图。limit 是压缩后的最长边，0 表示不压。
  static Future<XFile?> pickImage({int limit = 1600}) async {
    final x = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: limit.toDouble(),
      maxHeight: limit.toDouble(),
      imageQuality: 82, // 肉眼几乎无差，体积掉一半
    );
    return x;
  }

  /// 拍照
  static Future<XFile?> takePhoto({int limit = 1600}) async {
    return _picker.pickImage(
      source: ImageSource.camera,
      maxWidth: limit.toDouble(),
      maxHeight: limit.toDouble(),
      imageQuality: 82,
    );
  }

  /// 读图片宽高（不解码整张图，只读头部）
  static Future<(int, int)> imageSize(String path) async {
    try {
      final bytes = await File(path).openRead(0, 32).fold<List<int>>([], (a, b) => a..addAll(b));
      // PNG: 8 字节签名 + IHDR(4) + width(4) + height(4)
      if (bytes.length >= 24 && bytes[0] == 0x89 && bytes[1] == 0x50) {
        final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
        final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
        return (w, h);
      }
      // JPEG: 扫 SOF0/1/2 段
      if (bytes.length >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
        final all = await File(path).readAsBytes();
        var i = 2;
        while (i + 9 < all.length) {
          if (all[i] != 0xFF) { i++; continue; }
          final marker = all[i + 1];
          if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
            final h = (all[i + 5] << 8) | all[i + 6];
            final w = (all[i + 7] << 8) | all[i + 8];
            return (w, h);
          }
          final segLen = (all[i + 2] << 8) | all[i + 3];
          i += 2 + segLen;
        }
      }
    } catch (_) {}
    return (0, 0);
  }

  /// 人读的文件大小
  static String humanSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}
