import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'history.dart';
import 'models.dart';
import 'sticker.dart';

/// 本地库。它是缓存，不是真相 —— 删掉之后能和服务端重新对齐。
///
/// 两条纪律：
///   · 排序只认 seq，不认 created_at（多设备时钟不可能一致）
///   · state != sent 的消息不参与"最新消息"计算
class LocalDb {
  Database? _db;

  Future<void> open({String? accountKey}) async {
    final dir = await getApplicationSupportDirectory();
    final path = p.join(dir.path, accountKey == null ? 'loom.db' : 'loom-$accountKey.db');
    _db = await openDatabase(
      path,
      version: 6,
      onConfigure: (db) async {
        if (Platform.isLinux) {
          await db.execute('PRAGMA busy_timeout = 1500');
        }
      },
      onCreate: (db, v) async {
        await db.execute('''
CREATE TABLE messages (
  client_msg_id TEXT PRIMARY KEY,
  server_id     INTEGER,
  cid           TEXT NOT NULL,
  seq           INTEGER NOT NULL DEFAULT 0,
  from_uid      INTEGER NOT NULL,
  from_name     TEXT NOT NULL DEFAULT '',
  from_avatar   TEXT NOT NULL DEFAULT '',
  content       TEXT NOT NULL,
  kind          INTEGER NOT NULL DEFAULT 0,
  created_at    INTEGER NOT NULL,
  state         INTEGER NOT NULL,
  recalled      INTEGER NOT NULL DEFAULT 0
)''');
        await db.execute('CREATE INDEX idx_msg_cid_seq ON messages(cid, seq)');
        await db.execute('''
CREATE TABLE stickers (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  md5        TEXT NOT NULL UNIQUE,
  name       TEXT NOT NULL DEFAULT '',
  desc       TEXT NOT NULL DEFAULT '',
  note       TEXT NOT NULL DEFAULT '',
  source     TEXT NOT NULL DEFAULT '',
  favorite   INTEGER NOT NULL DEFAULT 0,
  file       TEXT NOT NULL DEFAULT '',
  size       INTEGER NOT NULL DEFAULT 0,
  media_type TEXT NOT NULL DEFAULT '',
  width      INTEGER NOT NULL DEFAULT 0,
  height     INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT 0
)''');
        await db.execute('CREATE INDEX idx_sticker_md5 ON stickers(md5)');
        await db.execute('''
CREATE TABLE convs (
  cid           TEXT PRIMARY KEY,
  peer_uid      INTEGER NOT NULL,
  peer_alias    TEXT NOT NULL,
  peer_name     TEXT NOT NULL,
  kind          INTEGER NOT NULL DEFAULT 1,
  member_count  INTEGER NOT NULL DEFAULT 0,
  my_role       INTEGER NOT NULL DEFAULT 0,
  group_no      TEXT NOT NULL DEFAULT '',
  group_alias   TEXT NOT NULL DEFAULT '',
  notice        TEXT NOT NULL DEFAULT '',
  last_text     TEXT NOT NULL DEFAULT '',
  last_time     INTEGER NOT NULL DEFAULT 0,
  last_seq      INTEGER NOT NULL DEFAULT 0,
  unread        INTEGER NOT NULL DEFAULT 0,
  last_read_seq INTEGER NOT NULL DEFAULT 0,
  is_pinned     INTEGER NOT NULL DEFAULT 0,
  is_muted      INTEGER NOT NULL DEFAULT 0
)''');
      },
      // 每次打开都对齐一次列。
      //
      // 为什么不用「按版本号一次性迁移」：上一版给 convs 加了 group_alias，
      // 却忘了把版本号从 5 提到 6 —— 已经升到 5 的库永远不会再跑那段迁移，
      // 于是 upsertConversation 写 group_alias 时抛 "no such column"，
      // 整个会话列表拉不出来（发一条消息才"激活"，因为那条路径只 update 旧列）。
      // 对齐列这件事本来就该幂等：缺什么补什么，和版本号无关。
      onOpen: (db) async {
        await ensureColumns(db);
        await ensureStickerTable(db);
      },
      onUpgrade: (db, from, to) async {
        await ensureColumns(db);
        // v3 → v4：消息缓存存下发送者名字/头像。
        //
        // 不加这两列会出现什么：群聊里所有人都是「用户 3」——因为列表是**从本地缓存读的**，
        // 服务端虽然把 from_name 发过来了，落库时被丢掉，读出来就成了空。
        // 表现上像「群聊头像名字没做」，实际是缓存把字段吃了。
        if (from < 4) {
          for (final col in [
            "from_name TEXT NOT NULL DEFAULT ''",
            "from_avatar TEXT NOT NULL DEFAULT ''",
          ]) {
            try {
              await db.execute('ALTER TABLE messages ADD COLUMN $col');
            } catch (_) {
              // 已经加过就跳过
            }
          }
          // 旧行里没有发送者名字，留着就是一群「用户 3」。
          // 与其猜，不如清掉让它们从服务端重新拉 —— 服务端 JOIN users，名字总是全的。
          try {
            await db.execute('DELETE FROM messages');
          } catch (_) {}
        }
        // v4 → v5：会话缓存存下 kind 和群相关字段。
        //
        // 少了 kind 会发生什么：**所有群都被当成单聊**。列表是从本地缓存读的，
        // 读出 kind 走默认值 1 → isGroup=false → 点群标题进的是「uid=群id 的个人资料页」。
        // 上一轮「点群名进管理页」就是这么失效的：内存里是群，落盘再读出来不是了。
        if (from < 5) {
          for (final col in [
            'kind INTEGER NOT NULL DEFAULT 1',
            'member_count INTEGER NOT NULL DEFAULT 0',
            'my_role INTEGER NOT NULL DEFAULT 0',
            "group_no TEXT NOT NULL DEFAULT ''",
            "group_alias TEXT NOT NULL DEFAULT ''",
            "notice TEXT NOT NULL DEFAULT ''",
          ]) {
            try {
              await db.execute('ALTER TABLE convs ADD COLUMN $col');
            } catch (_) {
              // 已经加过就跳过
            }
          }
          // 旧行的 kind 都是默认值，用 cid 前缀兜底纠正一次
          try {
            await db.execute("UPDATE convs SET kind = 2 WHERE cid LIKE 'grp!_%' ESCAPE '!'");
          } catch (_) {}
        }
        // v1 → v2：会话加上未读/置顶/免打扰
        if (from < 3) {
          try {
            await db.execute('ALTER TABLE messages ADD COLUMN recalled INTEGER NOT NULL DEFAULT 0');
          } catch (_) {}
        }
        if (from < 2) {
          for (final col in [
            'unread INTEGER NOT NULL DEFAULT 0',
            'last_read_seq INTEGER NOT NULL DEFAULT 0',
            'is_pinned INTEGER NOT NULL DEFAULT 0',
            'is_muted INTEGER NOT NULL DEFAULT 0',
          ]) {
            try {
              await db.execute('ALTER TABLE convs ADD COLUMN $col');
            } catch (_) {
              // 已经加过就跳过
            }
          }
        }
      },
    );
  }

  /// 把所有"后加的列"对齐一遍：缺什么补什么（幂等）。
  ///
  /// 加列时忘了提版本号、或者用户从很老的库跳版上来，都靠这个兜住 ——
  /// 否则症状是「会话列表空了」，很难联想到是某个字段写不进去。
  @visibleForTesting
  static Future<void> ensureColumns(Database db) async {
    Future<Set<String>> cols(String table) async {
      final rows = await db.rawQuery('PRAGMA table_info($table)');
      return rows.map((r) => r['name'] as String).toSet();
    }

    Future<void> add(String table, Map<String, String> want) async {
      final have = await cols(table);
      for (final entry in want.entries) {
        if (have.contains(entry.key)) continue;
        try {
          await db.execute('ALTER TABLE $table ADD COLUMN ${entry.key} ${entry.value}');
        } catch (_) {
          // 并发打开时可能刚被别的路径加上，忽略
        }
      }
    }

    await add('convs', {
      'peer_avatar': "TEXT NOT NULL DEFAULT ''",
      'unread': 'INTEGER NOT NULL DEFAULT 0',
      'last_read_seq': 'INTEGER NOT NULL DEFAULT 0',
      'is_pinned': 'INTEGER NOT NULL DEFAULT 0',
      'is_muted': 'INTEGER NOT NULL DEFAULT 0',
      'kind': 'INTEGER NOT NULL DEFAULT 1',
      'member_count': 'INTEGER NOT NULL DEFAULT 0',
      'my_role': 'INTEGER NOT NULL DEFAULT 0',
      "group_no": "TEXT NOT NULL DEFAULT ''",
      "group_alias": "TEXT NOT NULL DEFAULT ''",
      "notice": "TEXT NOT NULL DEFAULT ''",
    });
    await add('messages', {
      // 旧缓存丢失了类型。保留未知值，服务端历史合并时可补齐。
      'kind': 'INTEGER NOT NULL DEFAULT 0',
      'recalled': 'INTEGER NOT NULL DEFAULT 0',
      'edited_at': 'INTEGER NOT NULL DEFAULT 0',
      "from_name": "TEXT NOT NULL DEFAULT ''",
      "from_avatar": "TEXT NOT NULL DEFAULT ''",
    });

    // 老行的 kind 都是默认值，用 cid 前缀纠正一次（幂等）
    try {
      await db.execute("UPDATE convs SET kind = 2 WHERE cid LIKE 'grp!_%' ESCAPE '!' AND kind = 1");
    } catch (_) {}
  }

  /// 表情库表。老库升级上来没有这张表，所以用 CREATE TABLE IF NOT EXISTS
  /// 在每次打开时兜底建一次（和 ensureColumns 一样幂等，不依赖版本号）。
  @visibleForTesting
  static Future<void> ensureStickerTable(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS stickers (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  md5        TEXT NOT NULL UNIQUE,
  name       TEXT NOT NULL DEFAULT '',
  desc       TEXT NOT NULL DEFAULT '',
  note       TEXT NOT NULL DEFAULT '',
  source     TEXT NOT NULL DEFAULT '',
  favorite   INTEGER NOT NULL DEFAULT 0,
  file       TEXT NOT NULL DEFAULT '',
  size       INTEGER NOT NULL DEFAULT 0,
  media_type TEXT NOT NULL DEFAULT '',
  width      INTEGER NOT NULL DEFAULT 0,
  height     INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT 0
)''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_sticker_md5 ON stickers(md5)');
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  /// 数据库是否已经打开。没打开时上层不该崩 —— 宁可只用内存缓存，
  /// 也不要让「本地缓存暂时不可用」变成白屏。
  bool get isOpen => _db != null;

  Database get _d {
    final db = _db;
    if (db == null) throw StateError('LocalDb 尚未 open()');
    return db;
  }

  // ─── 消息 ──────────────────────────────────────────────

  /// 幂等写入：同一 client_msg_id 重复 upsert 不会产生两条。
  Future<void> upsertMessage(ChatMessage m) async {
    final values = {
      'client_msg_id': m.clientMsgId,
      'server_id': m.serverId,
      'cid': m.cid,
      'seq': m.seq,
      'from_uid': m.fromUid,
      'from_name': m.fromName,
      'from_avatar': m.fromAvatar,
      'content': m.content,
      'kind': m.kind,
      'created_at': m.createdAt,
      'state': m.state.index,
      'edited_at': m.editedAt,
    };
    final columns = values.keys.join(', ');
    final marks = List.filled(values.length, '?').join(', ');
    await _d.rawInsert(
      'INSERT OR REPLACE INTO messages ($columns, recalled) '
      'SELECT $marks, max(?, coalesce((SELECT recalled FROM messages WHERE client_msg_id = ?), 0)) '
      'WHERE NOT EXISTS (SELECT 1 FROM messages WHERE client_msg_id = ? AND edited_at > ?)',
      [...values.values, m.recalled ? 1 : 0, m.clientMsgId, m.clientMsgId, m.editedAt],
    );
    if (m.serverId case final int id when m.recalled) await markRecalled(id);
  }

  Future<bool> refreshEditedPreview(ChatMessage message) async {
    if (message.recalled) return false;
    final affected = await _d.rawUpdate(
      'UPDATE convs SET last_text = (SELECT content FROM messages WHERE client_msg_id = ?) '
      'WHERE cid = ? AND last_seq = ? AND EXISTS ('
      'SELECT 1 FROM messages WHERE client_msg_id = ? AND recalled = 0)',
      [message.clientMsgId, message.cid, message.seq, message.clientMsgId],
    );
    return affected > 0;
  }

  Future<void> confirmMessage({
    required String clientMsgId,
    required int serverId,
    required int seq,
  }) async {
    // 原地 UPDATE，不删不插 —— 否则列表会跳动
    await _d.update(
      'messages',
      {'server_id': serverId, 'seq': seq, 'state': MsgState.sent.index},
      where: 'client_msg_id = ?',
      whereArgs: [clientMsgId],
    );
  }

  Future<void> markRecalled(int serverId) async {
    await _d.update('messages', {'recalled': 1}, where: 'server_id = ?', whereArgs: [serverId]);
  }

  Future<void> markFailed(String clientMsgId) async {
    await _d.update(
      'messages',
      {'state': MsgState.failed.index},
      where: 'client_msg_id = ?',
      whereArgs: [clientMsgId],
    );
  }

  Future<void> deleteMessage(String clientMsgId) async {
    await _d.delete('messages', where: 'client_msg_id = ?', whereArgs: [clientMsgId]);
  }

  /// 按 seq 升序取。seq=0 的是还没 ack 的本地消息，用 created_at 兜底排在末尾。
  Future<bool> hasMessage(String clientMsgId) async {
    final rows = await _d.query('messages',
        columns: ['client_msg_id'], where: 'client_msg_id = ?',
        whereArgs: [clientMsgId], limit: 1);
    return rows.isNotEmpty;
  }

  Future<List<ChatMessage>> queuedStickers() async {
    final rows = await _d.query('messages', where: 'state = ?',
        whereArgs: [MsgState.queued.index], orderBy: 'created_at ASC');
    return rows.map(messageFromRow).toList();
  }

  Future<List<ChatMessage>> messagesOf(String cid) async {
    final rows = await _d.query(
      'messages',
      where: 'cid = ?',
      whereArgs: [cid],
      orderBy: 'CASE WHEN seq = 0 THEN 1 ELSE 0 END, seq ASC, created_at ASC',
    );
    return rows.map(messageFromRow).toList();
  }

  /// 首屏：只要最近一页，外加本机还没 ack 的消息（seq=0，永远得显示）。
  ///
  /// 老的 `messagesOf` 会把整库读进内存；会话长了之后打开聊天页
  /// 就要 decode 几千条，首帧明显卡。这里改成 `seq DESC LIMIT n` 再翻转。
  Future<MessagePage> recentMessages(
    String cid, {
    int limit = historyFirstPageSize,
  }) async {
    final rows = await _d.query(
      'messages',
      where: 'cid = ? AND seq > 0',
      whereArgs: [cid],
      orderBy: 'seq DESC',
      limit: limit + 1,
    );
    final hasMore = rows.length > limit;
    final page = (hasMore ? rows.sublist(0, limit) : rows).reversed
        .map(messageFromRow)
        .toList();
    // 待发/失败的消息没有 seq，按 created_at 排在已 ack 之后。
    final pending = await _d.query(
      'messages',
      where: 'cid = ? AND seq = 0',
      whereArgs: [cid],
      orderBy: 'created_at ASC',
    );
    for (final row in pending) {
      page.add(messageFromRow(row));
    }
    return MessagePage(page, hasMore);
  }

  /// 更早一页：seq 倒序取 limit 条，返回时翻转成升序。
  Future<MessagePage> messagesBefore(
    String cid, {
    required int beforeSeq,
    int limit = historyPageSize,
  }) async {
    if (beforeSeq <= 0) return const MessagePage([], false);
    final rows = await _d.query(
      'messages',
      where: 'cid = ? AND seq > 0 AND seq < ?',
      whereArgs: [cid, beforeSeq],
      orderBy: 'seq DESC',
      limit: limit + 1,
    );
    final hasMore = rows.length > limit;
    final page = (hasMore ? rows.sublist(0, limit) : rows).reversed
        .map(messageFromRow)
        .toList();
    return MessagePage(page, hasMore);
  }

  /// 一行 messages → ChatMessage。所有读消息的路径共用，避免字段漏读。
  static ChatMessage messageFromRow(Map<String, Object?> r) {
    final stateIdx = r['state'] as int? ?? 0;
    return ChatMessage(
      clientMsgId: r['client_msg_id'] as String,
      serverId: r['server_id'] as int?,
      cid: r['cid'] as String,
      seq: r['seq'] as int? ?? 0,
      fromUid: r['from_uid'] as int? ?? 0,
      fromName: r['from_name'] as String? ?? '',
      fromAvatar: r['from_avatar'] as String? ?? '',
      content: r['content'] as String? ?? '',
      kind: r['kind'] as int? ?? 0,
      createdAt: r['created_at'] as int? ?? 0,
      state: MsgState.values[stateIdx.clamp(0, MsgState.values.length - 1)],
      editedAt: r['edited_at'] as int? ?? 0,
      recalled: (r['recalled'] as int? ?? 0) == 1,
    );
  }

  Future<int> maxSeq(String cid) async {
    final r = await _d.rawQuery('SELECT MAX(seq) AS m FROM messages WHERE cid = ?', [cid]);
    return (r.first['m'] as int?) ?? 0;
  }

  // ─── 会话 ──────────────────────────────────────────────

  Future<void> upsertConversation(Conversation c) async {
    await _d.insert('convs', {
      'cid': c.id,
      'peer_uid': c.peerUid,
      'peer_alias': c.peerAlias,
      'peer_name': c.peerName,
      'peer_avatar': c.peerAvatar,
      'kind': c.kind,
      'member_count': c.memberCount,
      'my_role': c.myRole,
      'group_no': c.groupNo,
      'group_alias': c.groupAlias,
      'notice': c.notice,
      'last_text': c.lastText,
      'last_time': c.lastTime,
      'last_seq': c.lastSeq,
      'unread': c.unread,
      'last_read_seq': c.lastReadSeq,
      'is_pinned': c.isPinned ? 1 : 0,
      'is_muted': c.isMuted ? 1 : 0,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 只更新会话状态（未读/置顶/免打扰），不动消息预览
  Future<void> updateConversationState(
    String cid, {
    int? unread,
    int? lastReadSeq,
    bool? isPinned,
    bool? isMuted,
  }) async {
    final m = <String, Object?>{};
    if (unread != null) m['unread'] = unread;
    if (lastReadSeq != null) m['last_read_seq'] = lastReadSeq;
    if (isPinned != null) m['is_pinned'] = isPinned ? 1 : 0;
    if (isMuted != null) m['is_muted'] = isMuted ? 1 : 0;
    if (m.isEmpty) return;
    await _d.update('convs', m, where: 'cid = ?', whereArgs: [cid]);
  }

  Future<void> touchConversation({
    required String cid,
    required String lastText,
    required int lastTime,
    required int lastSeq,
  }) async {
    await _d.update(
      'convs',
      {'last_text': lastText, 'last_time': lastTime, 'last_seq': lastSeq},
      where: 'cid = ?',
      whereArgs: [cid],
    );
  }

  Future<void> removeConversation(String cid) async {
    await _d.delete('convs', where: 'cid = ?', whereArgs: [cid]);
  }

  Future<List<Conversation>> conversations() async {
    final rows = await _d.query('convs', orderBy: 'is_pinned DESC, last_time DESC');
    return rows.map(_convFromRow).toList();
  }

  Future<Conversation?> conversation(String cid) async {
    final rows = await _d.query('convs', where: 'cid = ?', whereArgs: [cid], limit: 1);
    if (rows.isEmpty) return null;
    return _convFromRow(rows.first);
  }

  /// 一行 convs → Conversation（映射本身在模型层，见 Conversation.fromRow）。
  Conversation _convFromRow(Map<String, Object?> r) => Conversation.fromRow(r);

  Future<void> clearAll() async {
    await _d.delete('messages');
    await _d.delete('convs');
  }

  // ─── 表情库 ────────────────────────────────────────────

  /// 插入一条表情。md5 撞了返回 null（上层按「重复」处理），成功返回 id。
  Future<int?> insertSticker(Sticker s) async {
    try {
      return await _d.insert('stickers', s.toRow());
    } on DatabaseException {
      return null; // UNIQUE(md5) 冲突
    }
  }

  Future<List<Sticker>> stickers({bool favoritesOnly = false}) async {
    final rows = await _d.query(
      'stickers',
      where: favoritesOnly ? 'favorite = 1' : null,
      orderBy: 'created_at DESC, id DESC',
    );
    return rows.map(Sticker.fromRow).toList();
  }

  Future<Sticker?> stickerByMd5(String md5) async {
    final rows = await _d.query('stickers', where: 'md5 = ?', whereArgs: [md5], limit: 1);
    if (rows.isEmpty) return null;
    return Sticker.fromRow(rows.first);
  }

  /// 同库内是否已经存在同名（忽略 id 自身，供改名时判断重名）。
  Future<bool> hasStickerName(String name, {int exceptId = 0}) async {
    final rows = await _d.query(
      'stickers',
      columns: ['id'],
      where: exceptId > 0 ? 'name = ? AND id <> ?' : 'name = ?',
      whereArgs: exceptId > 0 ? [name, exceptId] : [name],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> updateSticker(Sticker s) async {
    await _d.update('stickers', {
      'name': s.name,
      'desc': s.desc,
      'note': s.note,
      'source': s.source,
      'favorite': s.favorite ? 1 : 0,
    }, where: 'id = ?', whereArgs: [s.id]);
  }

  Future<void> deleteSticker(int id) async {
    await _d.delete('stickers', where: 'id = ?', whereArgs: [id]);
  }

  Future<int> stickerCount() async {
    final r = await _d.rawQuery('SELECT COUNT(*) AS c FROM stickers');
    return (r.first['c'] as int?) ?? 0;
  }

  Future<int> stickerBytes() async {
    final r = await _d.rawQuery('SELECT COALESCE(SUM(size), 0) AS s FROM stickers');
    return (r.first['s'] as int?) ?? 0;
  }

  Future<void> clearStickers() async {
    await _d.delete('stickers');
  }
}

/// 本地缓存的一页消息。
class MessagePage {
  final List<ChatMessage> messages;

  /// 本地库里还有更早的。
  final bool hasMore;

  const MessagePage(this.messages, this.hasMore);
}

/// c2c 会话 ID 必须两端一致：小 uid 在前。
String c2cId(int a, int b) {
  final x = a < b ? a : b;
  final y = a < b ? b : a;
  return 'c2c_${x}_$y';
}

/// 从 c2c_A_B 里取出对方
int peerOf(String cid, int me) {
  final parts = cid.split('_');
  if (parts.length != 3) return 0;
  final a = int.tryParse(parts[1]) ?? 0;
  final b = int.tryParse(parts[2]) ?? 0;
  if (a == me) return b;
  if (b == me) return a;
  return 0;
}

/// 判断是否桌面平台（决定要不要初始化 ffi）
bool get isDesktop => Platform.isLinux || Platform.isWindows || Platform.isMacOS;
