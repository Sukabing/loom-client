import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:loom/data/db.dart';
import 'package:loom/data/history.dart';
import 'package:loom/data/models.dart';

/// 会话列表"重启后空了"的回归测试。
///
/// 真机上发生过：上一版给 convs 加了 group_alias 却忘了提版本号，
/// 已经升到 v5 的库永远不会再跑那段迁移 → upsertConversation 写
/// group_alias 时抛 "no such column" → 整个列表拉不出来，
/// 只有发一条消息（那条路径只 update 旧列）才"激活"会话。
///
/// 现在列对齐是幂等的（每次打开都跑 _ensureColumns），这里直接构造一个
/// "缺列的老库"来验证它会自愈。
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('缺 group_alias 的老库：对齐后能正常写入会话', () async {
    final dir = await Directory.systemTemp.createTemp('loomdb');
    final path = '${dir.path}/old.db';

    // 手工造一个 v5 的库：convs 有 kind 但没有 group_alias
    final raw = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 5, onCreate: (db, _) async {
        await db.execute('''
CREATE TABLE convs (
  cid TEXT PRIMARY KEY, peer_uid INTEGER NOT NULL, peer_alias TEXT NOT NULL,
  peer_name TEXT NOT NULL, last_text TEXT NOT NULL DEFAULT '',
  last_time INTEGER NOT NULL DEFAULT 0, last_seq INTEGER NOT NULL DEFAULT 0,
  unread INTEGER NOT NULL DEFAULT 0, last_read_seq INTEGER NOT NULL DEFAULT 0,
  is_pinned INTEGER NOT NULL DEFAULT 0, is_muted INTEGER NOT NULL DEFAULT 0,
  kind INTEGER NOT NULL DEFAULT 1, member_count INTEGER NOT NULL DEFAULT 0,
  my_role INTEGER NOT NULL DEFAULT 0, group_no TEXT NOT NULL DEFAULT '',
  notice TEXT NOT NULL DEFAULT ''
)''');
        await db.execute('''
CREATE TABLE messages (
  client_msg_id TEXT PRIMARY KEY, server_id INTEGER, cid TEXT NOT NULL,
  seq INTEGER NOT NULL DEFAULT 0, from_uid INTEGER NOT NULL,
  content TEXT NOT NULL, created_at INTEGER NOT NULL,
  state INTEGER NOT NULL, recalled INTEGER NOT NULL DEFAULT 0
)''');
      }),
    );
    await raw.insert('convs', {
      'cid': 'grp_3',
      'peer_uid': 3,
      'peer_alias': '',
      'peer_name': '老群',
      'kind': 1, // 老数据：群被记成了单聊
    });
    await raw.insert('messages', {
      'client_msg_id': 'image-1',
      'server_id': 1,
      'cid': 'grp_3',
      'seq': 1,
      'from_uid': 2,
      'content': '{"file_id":"f_image"}',
      'created_at': 1,
      'state': MsgState.sent.index,
    });
    await raw.close();

    // 用真实代码打开它（内部会跑 onOpen → _ensureColumns）
    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 6,
        onCreate: (_, __) async {},
        // 直接调生产代码：缺什么补什么
        onOpen: LocalDb.ensureColumns,
      ),
    );

    // ① 列补上了
    final cols = (await db.rawQuery('PRAGMA table_info(convs)'))
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols, contains('group_alias'));

    // ② 能写带 group_alias 的行（这就是原来会抛 no such column 的那一句）
    await db.insert('convs', {
      'cid': 'grp_4',
      'peer_uid': 4,
      'peer_alias': '',
      'peer_name': '新群',
      'kind': 2,
      'group_alias': 'ab12',
      'group_no': '12345678',
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    final rows = await db.query('convs', orderBy: 'cid');
    expect(rows.length, 2);
    // ③ 老群的 kind 被前缀纠正成 2（不然它会显示成单聊、点标题进资料卡）
    final old = rows.firstWhere((r) => r['cid'] == 'grp_3');
    expect(old['kind'], 2);
    final added = rows.firstWhere((r) => r['cid'] == 'grp_4');
    expect(added['group_alias'], 'ab12');

    // 已落盘的旧消息和服务端版本排序权重相同，服务端仍能补齐类型。
    final cached = LocalDb.messageFromRow((await db.query('messages')).single);
    final synced = ChatMessage(
      clientMsgId: cached.clientMsgId,
      serverId: cached.serverId,
      cid: cached.cid,
      seq: cached.seq,
      fromUid: cached.fromUid,
      content: cached.content,
      createdAt: cached.createdAt,
      state: cached.state,
      kind: MsgKind.image,
    );
    expect(cached.kind, 0);
    final merged = mergeMessages([cached], [synced]).single;
    expect(merged.kind, MsgKind.image);
    expect(merged.fileId, 'f_image');

    await db.close();
    await dir.delete(recursive: true);
  });
}
