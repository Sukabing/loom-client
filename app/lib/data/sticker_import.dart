import 'dart:convert';

/// 文件夹批量导入的表情元数据来源：`index.json`。
///
/// 全部是纯函数，方便单元测试：坏记录单独报告，不阻断整批导入。

/// `index.json` 里的一条。`key` 是用于和文件关联的原始键
/// （`file` / `key` / `name` 字段，或对象键名）。
class StickerIndexEntry {
  final String key;
  final String name;
  final String desc;
  final String note;
  final String source;

  const StickerIndexEntry({
    required this.key,
    this.name = '',
    this.desc = '',
    this.note = '',
    this.source = '',
  });
}

/// 解析 `index.json` 文本。
///
/// 支持两种顶层：
///   · 数组：`[{"file":"在听.gif","desc":"..."}]`
///   · 对象：`{"在听.gif":{"desc":"..."}}`（键名当关联键）
///
/// 单个条目可识别的关联字段按优先级：`file` → `key` → `name`。
/// 元数据字段可识别：`name` / `desc` / `note` / `source`，以及中文键 `出处`。
///
/// 解析失败或结构不识别时返回空列表（调用方回退到「按文件名导入」），
/// 绝不抛异常。
List<StickerIndexEntry> parseStickerIndex(String jsonText) {
  if (jsonText.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(jsonText);
    if (decoded is List) return _fromList(decoded);
    if (decoded is Map) return _fromMap(decoded);
    return const [];
  } catch (_) {
    return const [];
  }
}

List<StickerIndexEntry> _fromList(List list) {
  final out = <StickerIndexEntry>[];
  for (final item in list) {
    if (item is! Map) continue;
    final meta = _metaOf(item);
    final key = _keyOf(item);
    if (key.isEmpty) continue;
    out.add(StickerIndexEntry(
      key: key,
      name: meta.name,
      desc: meta.desc,
      note: meta.note,
      source: meta.source,
    ));
  }
  return out;
}

List<StickerIndexEntry> _fromMap(Map map) {
  final out = <StickerIndexEntry>[];
  map.forEach((k, v) {
    final key = '$k';
    if (v is Map) {
      final meta = _metaOf(v);
      // 对象里显式给的 name 若为空，用键名当显示名。
      out.add(StickerIndexEntry(
        key: key,
        name: meta.name.isNotEmpty ? meta.name : _stemOf(key),
        desc: meta.desc,
        note: meta.note,
        source: meta.source,
      ));
    } else {
      out.add(StickerIndexEntry(key: key, name: _stemOf(key)));
    }
  });
  return out;
}

/// 条目里用于和文件关联的键：`file` → `key` → `name`。
String _keyOf(Map m) {
  for (final k in ['file', 'key', 'name']) {
    final v = m[k];
    if (v is String && v.isNotEmpty) return v;
  }
  return '';
}

/// 条目里的元数据。`出处` 与 `source` 等价。
({String name, String desc, String note, String source}) _metaOf(Map m) {
  String s(String key) => m[key] is String ? m[key] as String : '';
  return (
    name: s('name'),
    desc: s('desc'),
    note: s('note'),
    source: s('source').isNotEmpty ? s('source') : s('出处'),
  );
}

/// 去扩展名的主干：`在听.gif` → `在听`。
String _stemOf(String filename) {
  final i = filename.lastIndexOf('.');
  // 没有点、或点是首字符（隐藏文件）时整个当主干。
  if (i <= 0) return filename;
  return filename.substring(0, i);
}

/// 给一个文件名找 index 里的元数据。
///
/// 关联顺序：`file` 精确匹配（含扩展名）→ 按文件名主干匹配。
/// 都没有则返回 null，调用方按「文件名主干当默认名」兜底。
StickerIndexEntry? matchStickerIndex(
  List<StickerIndexEntry> entries,
  String filename,
) {
  if (entries.isEmpty) return null;
  for (final e in entries) {
    if (e.key == filename) return e;
  }
  final stem = _stemOf(filename);
  for (final e in entries) {
    if (e.key == stem || _stemOf(e.key) == stem) return e;
  }
  return null;
}

/// 文件名主干 → 默认显示名。
String stickerNameFromFilename(String filename) => _stemOf(filename);

/// 去重命名：目标名已存在时加确定编号后缀 `name (2)`、`name (3)`…
String stickerRenamed(String base, Set<String> taken) {
  if (!taken.contains(base)) return base;
  var i = 2;
  while (taken.contains('$base ($i)')) {
    i++;
  }
  return '$base ($i)';
}

/// 导入结果的分类汇总。
class StickerImportReport {
  int imported = 0;
  int duplicated = 0;
  int skipped = 0;
  int failed = 0;

  /// 坏记录 / 失败文件的原因（文件 → 原因），供结果页展示。
  final List<(String, String)> failures = [];

  int get total => imported + duplicated + skipped + failed;

  @override
  String toString() =>
      '导入 $imported，重复 $duplicated，跳过 $skipped，失败 $failed';
}
