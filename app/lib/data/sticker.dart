import 'dart:convert';

/// 表情库的一条记录。只存本机，不做跨设备同步。
///
/// 关键约定：
///   · [md5] 是同一账号库内的去重键，相同内容只保留一条；
///   · [name] / [desc] / [note] / [source] 是本地可编辑资料，`note` 私密；
///   · [file] 是相对表情目录的文件名（`<md5>.<ext>`），保证不重名也不依赖原路径。
class Sticker {
  final int id;

  /// 文件内容 MD5（hex，小写）。去重键。
  final String md5;

  /// 显示名（可编辑）。
  final String name;

  /// 描述（可编辑）。
  final String desc;

  /// 私密备注（默认绝不随消息发出）。
  final String note;

  /// 出处 / 来源信息（可选保存）。
  final String source;

  final bool favorite;

  /// 相对表情目录的文件名。
  final String file;

  final int size;
  final String mediaType;
  final int width;
  final int height;
  final int createdAt;

  const Sticker({
    this.id = 0,
    required this.md5,
    required this.name,
    this.desc = '',
    this.note = '',
    this.source = '',
    this.favorite = false,
    required this.file,
    this.size = 0,
    this.mediaType = '',
    this.width = 0,
    this.height = 0,
    this.createdAt = 0,
  });

  Sticker copyWith({
    String? name,
    String? desc,
    String? note,
    String? source,
    bool? favorite,
  }) =>
      Sticker(
        id: id,
        md5: md5,
        name: name ?? this.name,
        desc: desc ?? this.desc,
        note: note ?? this.note,
        source: source ?? this.source,
        favorite: favorite ?? this.favorite,
        file: file,
        size: size,
        mediaType: mediaType,
        width: width,
        height: height,
        createdAt: createdAt,
      );

  /// 一行 stickers → Sticker。所有读表情的路径共用，避免字段漏读。
  factory Sticker.fromRow(Map<String, Object?> r) => Sticker(
        id: r['id'] as int? ?? 0,
        md5: r['md5'] as String? ?? '',
        name: r['name'] as String? ?? '',
        desc: r['desc'] as String? ?? '',
        note: r['note'] as String? ?? '',
        source: r['source'] as String? ?? '',
        favorite: (r['favorite'] as int? ?? 0) == 1,
        file: r['file'] as String? ?? '',
        size: r['size'] as int? ?? 0,
        mediaType: r['media_type'] as String? ?? '',
        width: r['width'] as int? ?? 0,
        height: r['height'] as int? ?? 0,
        createdAt: r['created_at'] as int? ?? 0,
      );

  Map<String, Object?> toRow() => {
        'md5': md5,
        'name': name,
        'desc': desc,
        'note': note,
        'source': source,
        'favorite': favorite ? 1 : 0,
        'file': file,
        'size': size,
        'media_type': mediaType,
        'width': width,
        'height': height,
        'created_at': createdAt,
      };
}

/// 从一条消息 content 里解析出的表情元数据（发送方字段）。
///
/// 发送方只带名称和描述，不带备注。接收端把这些字段**只当作该条消息的说明**，
/// 不写入本地资料库；本地命名永远优先。
class StickerMeta {
  final bool isSticker;
  final String name;
  final String desc;

  const StickerMeta({
    this.isSticker = false,
    this.name = '',
    this.desc = '',
  });

  static const none = StickerMeta();
}

/// 拼一条图片消息的 content JSON。表情在原图字段之上增量加 sticker 字段，
/// 老客户端忽略未知字段、继续当普通图片显示。
///
/// [stickerMeta] 为 null 时就是普通图片消息（现有行为不变）。
String buildImageContent({
  required String fileId,
  required String name,
  int? size,
  int? width,
  int? height,
  StickerMeta? stickerMeta,
}) {
  final map = <String, dynamic>{
    'file_id': fileId,
    'name': name,
    if (size != null && size > 0) 'size': size,
    if (width != null && width > 0) 'width': width,
    if (height != null && height > 0) 'height': height,
  };
  if (stickerMeta != null && stickerMeta.isSticker) {
    map['sticker'] = true;
    map['sticker_name'] = stickerMeta.name;
    if (stickerMeta.desc.isNotEmpty) map['sticker_desc'] = stickerMeta.desc;
    // 首版绝不发送 note：备注是私密数据，只在本次明确开启时才允许出现。
  }
  return jsonEncode(map);
}

/// 从消息 content 里解析表情元数据。不是表情、或 content 不是合法 JSON 时
/// 返回 [StickerMeta.none]。
StickerMeta parseStickerMeta(String content) {
  if (!content.startsWith('{')) return StickerMeta.none;
  try {
    final j = jsonDecode(content);
    if (j is! Map) return StickerMeta.none;
    final isSticker = j['sticker'] == true;
    if (!isSticker) return StickerMeta.none;
    return StickerMeta(
      isSticker: true,
      name: j['sticker_name'] is String ? j['sticker_name'] as String : '',
      desc: j['sticker_desc'] is String ? j['sticker_desc'] as String : '',
    );
  } catch (_) {
    return StickerMeta.none;
  }
}

/// 解析图片消息 content 里的宽高（普通图片和表情共用）。
({int width, int height}) parseImageSize(String content) {
  try {
    final j = jsonDecode(content);
    if (j is Map) {
      final w = j['width'];
      final h = j['height'];
      return (
        width: w is num ? w.toInt() : 0,
        height: h is num ? h.toInt() : 0,
      );
    }
  } catch (_) {}
  return (width: 0, height: 0);
}

/// 大图页「元数据来源」显示模式。
enum StickerSourceMode {
  /// 只看自己的（默认）：无本地匹配时回退到对方字段。
  mine,

  /// 只看对方的。
  peer,

  /// 两者都显示。
  both,
}

/// 大图页的显示数据：本地与发送方两组名称、描述**各自保留**，不做优先级合并。
///
/// 「两者都显示」需要两边分别可辨认，所以这里不合并字段；
/// 单组模式（mine / peer）由 [mine] / [peer] 提供，任一侧字段为空就空着，
/// 由页面隐藏对应空字段。
class StickerDisplay {
  final String localName;
  final String localDesc;
  final String peerName;
  final String peerDesc;

  const StickerDisplay({
    this.localName = '',
    this.localDesc = '',
    this.peerName = '',
    this.peerDesc = '',
  });

  /// 本地是否有任何资料（决定 mine 模式是否回退到对方）。
  bool get hasLocal => localName.isNotEmpty || localDesc.isNotEmpty;

  /// 「只看自己的」：本地有资料用本地，否则回退到对方（保证仍可读）。
  ({String name, String desc}) get mine =>
      hasLocal ? (name: localName, desc: localDesc) : (name: peerName, desc: peerDesc);

  /// 「只看对方的」。
  ({String name, String desc}) get peer => (name: peerName, desc: peerDesc);
}

/// 汇总一条图片消息在大图页可展示的本地 / 发送方元数据。
///
/// 规则（策划表 P0/P1）：
///   · 本地按 MD5 命中的表情资料优先，本地命名不被发送方覆盖；
///   · 发送方字段只作为该条消息的说明；
///   · 模式的选择和渲染交给详情页，这里只负责把两组字段原样交出来。
StickerDisplay resolveStickerDisplay({
  required StickerMeta peer,
  required Sticker? local,
}) =>
    StickerDisplay(
      localName: local?.name ?? '',
      localDesc: local?.desc ?? '',
      peerName: peer.name,
      peerDesc: peer.desc,
    );

/// 支持的表情图片扩展名（含动图 GIF）。
const kStickerImageExts = <String>['png', 'jpg', 'jpeg', 'gif', 'webp'];

/// 从扩展名（不含点，小写）猜媒体类型。
String stickerMediaTypeOf(String ext) {
  switch (ext) {
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    default:
      return 'application/octet-stream';
  }
}
