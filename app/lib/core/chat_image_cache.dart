import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../data/api.dart';

/// 聊天图片的磁盘缓存。
///
/// 图片消息只带 file_id，正文里没有原始文件；每次滚动都重新走一遍
/// `/api/files/{id}` 既慢又费流量。这里按「服务器 + file_id」落一份原图，
/// 缩略图和大图都从同一份文件解码，失败时再回源。
class ChatImageCache {
  ChatImageCache._();

  static final ChatImageCache instance = ChatImageCache._();

  /// 最多保留的缓存文件数，超过后按修改时间从旧到新删。
  static const int _maxFiles = 300;

  /// 缓存按账号隔离：同一台服务器上换了账号，同一个 file_id 也不能复用。
  static String accountSegment(int accountId) => accountId > 0 ? 'u$accountId' : 'anon';

  /// 只有服务端明确回 410 才算「附件已清理」；404 可能是无权限或从未存在。
  static bool isCleanedStatus(int? status) => status == 410;

  /// 缓存目录里的服务器段：完整地址（协议 + 主机 + 端口）的短哈希。
  ///
  /// 不把非字母数字替换成 `_` 来起目录名：那种折叠不是单射，
  /// `a-b.example.com` 和 `a.b.example.com` 在协议与端口相同时会落到同一个
  /// 目录，两台服务器上账号 ID 与 file_id 再撞一次，就会读到另一台的图片。
  /// 哈希取 16 位十六进制（64 bit），地址之间实际不会撞，且同一地址在
  /// iOS / Android / 桌面上的结果一致，缓存不会因为换平台失效。
  static String serverSegment(String baseUrl) =>
      sha256.convert(utf8.encode(baseUrl)).toString().substring(0, 16);

  final Map<String, Future<ChatImageResult>> _inflight = {};

  final Map<String, Directory> _dirs = {};

  /// 目录按「服务器 + 账号」缓存；scope 由调用方一路传下来，
  /// 不再读实例字段，避免两个账号同时加载时互相改到对方的目录。
  ///
  /// [baseUrl] 是发起加载时固定的服务器地址：目录名里的服务器段由
  /// [serverSegment] 从它算，不再在这里读 `Config.httpBase`。
  Future<Directory> _directory(String scope, String baseUrl, int accountId) async {
    final cached = _dirs[scope];
    if (cached != null) return cached;
    final support = await getApplicationSupportDirectory();
    final dir = Directory(
      '${support.path}/chat-images/${serverSegment(baseUrl)}/${accountSegment(accountId)}',
    );
    if (!await dir.exists()) await dir.create(recursive: true);
    _dirs[scope] = dir;
    return dir;
  }

  File _fileFor(Directory dir, String fileId) {
    final safe = fileId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return File('${dir.path}/$safe.img');
  }

  /// 同一 file_id 的并发请求合并成一次下载。
  ///
  /// 服务器完整地址、账号 ID、token、设备 ID 在这个入口、第一次 await 之前
  /// 一次性固定成快照。查缓存目录是异步的，这期间用户可能已经切服切号：
  /// 目录、去重键和真正的 HTTP 请求必须用同一份快照，旧请求就只认原配置。
  ///
  /// [token] 是调用方更早捕获的值，null 表示发起时未登录 —— 那就一路无 token，
  /// 不会在排队期间捡起新账号的登录凭据。
  Future<ChatImageResult> load(
    Api api,
    String fileId, {
    required int accountId,
    String? token,
  }) {
    final binding = api.bindRequest().withToken(token);
    final scope = '${binding.baseUrl}|$accountId';
    final key = '$scope|$fileId';
    final running = _inflight[key];
    if (running != null) return running;
    final future = _load(api, binding, fileId, scope, accountId);
    _inflight[key] = future;
    // 回调里只做删除、不交出任何 Future。
    //
    // `whenComplete` 会把回调返回的 Future 也等进去；`_inflight.remove(key)`
    // 交回来的正是 `future` 自己，等于让这个 Future 等自己 —— 它永远不会完成，
    // 调用方的 FutureBuilder 就一直停在占位图。
    unawaited(future.whenComplete(() {
      _inflight.remove(key);
    }));
    return future;
  }

  /// 全程只用 [binding] 里的地址和凭据；这里没有再读任何全局状态。
  Future<ChatImageResult> _load(
    Api api,
    ApiBinding binding,
    String fileId,
    String scope,
    int accountId,
  ) async {
    try {
      final dir = await _directory(scope, binding.baseUrl, accountId);
      final file = _fileFor(dir, fileId);
      if (await file.exists() && await file.length() > 0) {
        return ChatImageResult.ready(file);
      }

      // 快照里的 token 可能为 null：发起时没登录，下载就不带凭据，
      // 也绝不回退到排队期间新登录的账号。
      final response = await api.downloadFileWithStatus(fileId, binding: binding);
      final status = response.status;
      if (isCleanedStatus(status)) {
        return ChatImageResult.cleaned();
      }
      final bytes = response.bytes;
      if (bytes == null || bytes.isEmpty) {
        return ChatImageResult.failed();
      }
      final temp = File('${file.path}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(file.path);
      _prune(dir);
      return ChatImageResult.ready(file);
    } catch (_) {
      return ChatImageResult.failed();
    }
  }

  /// 缓存目录别无限长；只删最旧的那批，失败也无所谓。
  Future<void> _prune(Directory dir) async {
    try {
      final files = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.img'))
          .cast<File>()
          .toList();
      if (files.length <= _maxFiles) return;
      final stats = <({File file, DateTime mtime})>[];
      for (final f in files) {
        try {
          stats.add((file: f, mtime: (await f.stat()).modified));
        } catch (_) {}
      }
      stats.sort((a, b) => a.mtime.compareTo(b.mtime));
      final removeCount = files.length - _maxFiles;
      for (var i = 0; i < removeCount && i < stats.length; i++) {
        try {
          await stats[i].file.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }
}

/// 一张聊天图片的加载结果：可显示、已清理、暂时失败。
class ChatImageResult {
  final File? file;
  final bool cleaned;

  const ChatImageResult._(this.file, this.cleaned);

  factory ChatImageResult.ready(File file) => ChatImageResult._(file, false);
  factory ChatImageResult.cleaned() => const ChatImageResult._(null, true);
  factory ChatImageResult.failed() => const ChatImageResult._(null, false);

  bool get ok => file != null;
}
