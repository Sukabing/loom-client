import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/history.dart';
import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/chat_page.dart';

/// 引用消息的解析与跳转。
///
/// 这类问题的表现都不是报错：气泡里冒出整串 JSON，或者点引用只弹一句
/// 「本机还没有这条原消息」——看起来像发出去了但引用没跟上。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('引用正文解析', () {
    test('只带 text/reply_to/quote、没有 at 也取正文', () {
      final content = jsonEncode({'text': '看这个', 'reply_to': 12, 'quote': '原话'});
      expect(ChatMessage.displayMessageText(content), '看这个');
    });

    test('附件消息优先显示附件名，不拿说明文字当正文', () {
      final content = jsonEncode({
        'file_id': 'f1',
        'name': '报告.pdf',
        'text': '说明文字',
      });
      expect(ChatMessage.displayMessageText(content), '[附件] 报告.pdf');
    });

    test('没有 text 的 JSON 原样返回', () {
      expect(ChatMessage.displayMessageText('{"foo":1}'), '{"foo":1}');
      expect(ChatMessage.displayMessageText('不是 JSON'), '不是 JSON');
    });
  });

  Widget wrap(AppState app, Widget home) => ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true),
          builder: (context, child) => FTheme(
            data: FThemes.zinc.light,
            child: FToaster(child: Material(child: child ?? const SizedBox.shrink())),
          ),
          home: home,
        ),
      );

  AppState seed() {
    final app = AppState();
    app.me = const Me(
      uid: 1,
      alias: 'a001',
      displayName: '我',
      deviceName: 'd',
      platform: 'linux',
      status: 1,
    );
    return app;
  }

  const c2c = Conversation(
    id: 'c2c_1_3',
    peerUid: 3,
    peerAlias: 'r53q',
    peerName: 'arch-desktop',
    lastText: '',
    lastTime: 0,
    lastSeq: 0,
  );

  List<ChatMessage> page(int from, int to) => [
        for (var seq = from; seq <= to; seq++)
          ChatMessage(
            clientMsgId: 'cm-$seq',
            serverId: seq,
            cid: c2c.id,
            seq: seq,
            fromUid: 3,
            fromName: '对方',
            content: '消息 $seq',
            createdAt: 1700000000000 + seq * 1000,
            state: MsgState.sent,
          ),
      ];

  List<ChatMessage> pageWithQuote(int from, int to, String content) {
    final list = page(from, to);
    final last = list.removeLast();
    list.add(ChatMessage(
      clientMsgId: last.clientMsgId,
      serverId: last.serverId,
      cid: last.cid,
      seq: last.seq,
      fromUid: last.fromUid,
      fromName: last.fromName,
      content: content,
      createdAt: last.createdAt,
      state: last.state,
    ));
    return list;
  }

  testWidgets('本机没有原消息时按 seq 补拉，再跳到引用位置', (tester) async {
    final app = seed();
    final messages = pageWithQuote(
      11,
      20,
      jsonEncode({'text': '回复你那条', 'at': <int>[], 'reply_to': 3, 'quote': '很早的话'}),
    );
    app.debugSeedMessages(c2c.id, messages);

    final requested = <int>[];
    app.debugQuotedPageLoader = (cid, beforeSeq, limit) async {
      requested.add(beforeSeq);
      return HistoryPage(
        messages: page(1, 10),
        hasMoreOlder: false,
        paged: true,
        maxSeq: 20,
      );
    };

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();
    expect(find.text('引用：很早的话'), findsOneWidget);

    await tester.tap(find.text('引用：很早的话'));
    await tester.pumpAndSettle();

    expect(requested, [4], reason: '以 seq+1 作页尾，取引用那条之前的一页');
    expect(find.text('回到最新消息'), findsOneWidget);
    // 锚点之前的消息不在这段视图里
    expect(find.text('消息 2'), findsNothing);
    expect(app.messagesOf(c2c.id).any((m) => m.seq == 3), isTrue);
  });

  testWidgets('补拉失败时不切锚点，页面留在最新消息', (tester) async {
    final app = seed();
    final messages = pageWithQuote(
      11,
      20,
      jsonEncode({'text': '回复', 'reply_to': 3, 'quote': '很早的话'}),
    );
    app.debugSeedMessages(c2c.id, messages);
    app.debugQuotedPageLoader = (cid, beforeSeq, limit) async => null;

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('引用：很早的话'));
    await tester.pumpAndSettle();

    expect(find.text('回到最新消息'), findsNothing);
    expect(find.text('回复'), findsOneWidget, reason: '补拉失败不影响现有消息');
  });
}
