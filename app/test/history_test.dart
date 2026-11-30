import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/history.dart';
import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';

/// 历史分页的纯逻辑测试：合并去重、旧版兼容、滚动锚点。
///
/// 这几件事出错的表现都不是"报错"，而是很隐蔽的体验问题：
/// 同一条消息出现两次、自己的消息发完变两条、上滑看历史时页面突然跳走。

ChatMessage msg({
  required String clientId,
  int? serverId,
  int seq = 0,
  int fromUid = 2,
  String content = '内容',
  int createdAt = 1700000000000,
  MsgState state = MsgState.sent,
  bool recalled = false,
}) =>
    ChatMessage(
      clientMsgId: clientId,
      serverId: serverId,
      cid: 'c2c_1_2',
      seq: seq,
      fromUid: fromUid,
      content: content,
      createdAt: createdAt,
      state: state,
      recalled: recalled,
    );

void main() {
  group('分页合并去重', () {
    test('本地待发的那条 ack 之后只剩一条，状态与 seq 更新', () {
      final pending = msg(
        clientId: 'local-1',
        fromUid: 1,
        content: '我发的',
        state: MsgState.sending,
        createdAt: 1700000005000,
      );
      final acked = msg(
        clientId: 'local-1',
        serverId: 42,
        seq: 7,
        fromUid: 1,
        content: '我发的',
        createdAt: 1700000005000,
      );

      final merged = mergeMessages([pending], [acked]);
      expect(merged, hasLength(1));
      expect(merged.single.serverId, 42);
      expect(merged.single.seq, 7);
      expect(merged.single.state, MsgState.sent);
    });

    test('同一 serverId 换了 clientMsgId（服务端没回带）也只留一条', () {
      final fromHistory = msg(clientId: 'srv-9', serverId: 9, seq: 3, content: '历史');
      final fromPush = msg(clientId: 'cm-push', serverId: 9, seq: 3, content: '历史');

      final merged = mergeMessages([fromHistory], [fromPush]);
      expect(merged, hasLength(1));
      expect(merged.single.serverId, 9);
      // 先来的那份保留 clientMsgId，但两条的键都指向它，后续不会再加一条
      final again = mergeMessages(merged, [fromPush]);
      expect(again, hasLength(1));
    });

    test('历史页 + 实时推送 + 重连补拉交叉重复：按稳定标识去重', () {
      final page = [
        msg(clientId: 'a', serverId: 1, seq: 1, content: '一'),
        msg(clientId: 'b', serverId: 2, seq: 2, content: '二'),
      ];
      final pushed = [
        msg(clientId: 'b', serverId: 2, seq: 2, content: '二'),
        msg(clientId: 'c', serverId: 3, seq: 3, content: '三'),
      ];
      final reconnect = [
        msg(clientId: 'a', serverId: 1, seq: 1, content: '一'),
        msg(clientId: 'c', serverId: 3, seq: 3, content: '三'),
      ];

      final merged = mergeMessages(mergeMessages(page, pushed), reconnect);
      expect(merged.map((m) => m.seq), [1, 2, 3]);
    });

    test('排序：已 ack 按 seq 升序，本地待发按时间排在最后', () {
      final merged = mergeMessages([
        msg(clientId: 'p1', fromUid: 1, content: '待发2', createdAt: 200),
        msg(clientId: 'b', serverId: 2, seq: 5, content: '五'),
        msg(clientId: 'p2', fromUid: 1, content: '待发1', createdAt: 100),
        msg(clientId: 'a', serverId: 1, seq: 2, content: '二'),
      ], const []);

      expect(merged.map((m) => m.content), ['二', '五', '待发1', '待发2']);
    });

    test('撤回是不可逆的：旧缓存没撤回、新数据撤回了，合并后保留撤回', () {
      final before = msg(clientId: 'x', serverId: 8, seq: 4, content: '原话');
      final after = msg(clientId: 'x', serverId: 8, seq: 4, content: '原话', recalled: true);
      expect(mergeMessages([before], [after]).single.recalled, isTrue);
      expect(mergeMessages([after], [before]).single.recalled, isTrue);
    });
  });

  group('has_more 兼容旧服务端', () {
    test('带 has_more=true：识别为新分页协议，还有更早', () {
      final page = HistoryPage.parse({
        'messages': [
          {'id': 3, 'cid': 'c2c_1_2', 'seq': 3, 'from_uid': 1, 'content': 'c', 'created_at': 3},
          {'id': 4, 'cid': 'c2c_1_2', 'seq': 4, 'from_uid': 1, 'content': 'd', 'created_at': 4},
        ],
        'has_more': true,
      });
      expect(page.paged, isTrue);
      expect(page.hasMoreOlder, isTrue);
      expect(page.messages, hasLength(2));
      expect(page.oldestSeq, 3);
      expect(page.maxSeq, 4);
    });

    test('带 has_more=false：翻到底了', () {
      final page = HistoryPage.parse({
        'messages': [
          {'id': 1, 'cid': 'c2c_1_2', 'seq': 1, 'from_uid': 1, 'content': 'a', 'created_at': 1},
        ],
        'has_more': false,
      });
      expect(page.paged, isTrue);
      expect(page.hasMoreOlder, isFalse);
    });

    test('没有 has_more（老服务端）：判为旧格式，交给 after_seq 全量兜底', () {
      final page = HistoryPage.parse({
        'messages': [
          {'id': 1, 'cid': 'c2c_1_2', 'seq': 1, 'from_uid': 1, 'content': 'a', 'created_at': 1},
        ],
        'max_seq': 1,
      });
      expect(page.paged, isFalse, reason: '不能把「没这个字段」误判成「支持分页」');
      expect(page.hasMoreOlder, isTrue, reason: '不知道还有没有时按"先当有"处理');
      expect(page.maxSeq, 1);
    });

    test('messages 缺失/为空也不崩', () {
      expect(HistoryPage.parse(const {'has_more': false}).messages, isEmpty);
      expect(HistoryPage.parse(const {}).paged, isFalse);
    });
  });

  group('滚动锚点', () {
    test('顶部插入后偏移加回增长量，用户看到的那条不动', () {
      expect(
        scrollOffsetAfterPrepend(pixels: 0, oldMaxExtent: 38, newMaxExtent: 538),
        500,
      );
      expect(
        scrollOffsetAfterPrepend(pixels: 12, oldMaxExtent: 38, newMaxExtent: 538),
        512,
      );
    });

    test('没有增长（加载失败 / 空页）时不动', () {
      expect(
        scrollOffsetAfterPrepend(pixels: 120, oldMaxExtent: 300, newMaxExtent: 300),
        120,
      );
      expect(
        scrollOffsetAfterPrepend(pixels: 120, oldMaxExtent: 300, newMaxExtent: 280),
        120,
      );
    });

    test('不越界：结果落在 [0, newMaxExtent]', () {
      expect(
        scrollOffsetAfterPrepend(pixels: -10, oldMaxExtent: 0, newMaxExtent: 0),
        0,
      );
      expect(
        scrollOffsetAfterPrepend(pixels: 900, oldMaxExtent: 100, newMaxExtent: 500),
        500,
      );
    });
  });

  group('旧版回退提示', () {
    test('只提示一次，取走即清（聊天页每次重建都会读它）', () {
      final app = AppState();
      final state = app.debugHistoryState('c2c_1_2');
      state.legacy = true;
      state.hasMoreOlder = false;
      state.legacyNoticePending = true;

      expect(app.takeLegacyHistoryNotice('c2c_1_2'), isTrue);
      expect(app.takeLegacyHistoryNotice('c2c_1_2'), isFalse);
      expect(app.hasOlderMessages('c2c_1_2'), isFalse);
    });

    test('没进过旧版回退时不会弹提示', () {
      final app = AppState();
      expect(app.takeLegacyHistoryNotice('c2c_1_9'), isFalse);
    });
  });
}
