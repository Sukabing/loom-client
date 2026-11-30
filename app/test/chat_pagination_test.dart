import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/history.dart';
import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/chat_page.dart';

/// 聊天页分页的组件测试。
///
/// 测的不是"接口有没有调"（那是单元测试的事），而是**首屏只渲染一页**、
/// **上滑之后条目变多、但用户正在看的那条不动**。上一轮这种"看起来做了"
/// 的功能就是在真机上被"上滑一下直接跳到最新"打回来的。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Widget wrap(AppState app, Widget home) => ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true),
          builder: (context, child) => FTheme(
            data: FThemes.zinc.light,
            child: Material(child: child ?? const SizedBox.shrink()),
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

  /// ListView.builder 的条目总数（含顶部"加载更早"那一条）。
  int itemCount(WidgetTester tester) {
    final list = tester.widget<ListView>(find.byType(ListView));
    final delegate = list.childrenDelegate as SliverChildBuilderDelegate;
    return delegate.childCount ?? 0;
  }

  testWidgets('首屏只渲染最近一页（10 条 + 顶部一条占位）', (tester) async {
    final app = seed();
    app.debugSeedMessages(c2c.id, page(11, 20));
    app.debugHistoryState(c2c.id).hasMoreOlder = true;

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();

    expect(itemCount(tester), 11, reason: '10 条消息 + 顶部的"加载更早"槽位');
    expect(find.text('消息 20'), findsOneWidget);
    // 更早的 10 条还没加载：不该在树上
    expect(find.text('消息 10'), findsNothing);
  });

  testWidgets('上滑加载更早一页：条目增加，原首条位置不跳', (tester) async {
    final app = seed();
    app.debugSeedMessages(c2c.id, page(11, 20));
    app.debugHistoryState(c2c.id).hasMoreOlder = true;

    final requestedBefore = <int>[];
    app.debugOlderPageLoader = (cid, beforeSeq, limit) async {
      expect(limit, 10);
      requestedBefore.add(beforeSeq);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      return HistoryPage(messages: page(1, 10), hasMoreOlder: false, paged: true, maxSeq: 10);
    };

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();
    expect(itemCount(tester), 11);

    // 拖到顶部触发翻页（初始停在底部，往下拖 = 内容上滑到最早）
    await tester.drag(find.byType(ListView), const Offset(0, 300));
    await tester.pump();
    // 记录"用户当前看到的那条"的位置：加载完成前后必须一致
    final anchorBefore = tester.getTopLeft(find.text('消息 11'));

    await tester.pump(const Duration(milliseconds: 120));
    await tester.pumpAndSettle();

    expect(requestedBefore, [11], reason: '更早一页要从当前最早的 seq 往前翻');
    expect(itemCount(tester), 21, reason: '10 条 + 10 条更早 + 顶部槽位');
    final anchorAfter = tester.getTopLeft(find.text('消息 11'));
    expect(anchorAfter.dy, closeTo(anchorBefore.dy, 0.6),
        reason: '前插更早一页后，用户正在看的那条不能跳');

    // 继续往上翻就能看到刚加载的那一页
    await tester.drag(find.byType(ListView), const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(find.text('消息 1'), findsOneWidget);
    expect(app.hasOlderMessages(c2c.id), isFalse);
  });

  testWidgets('桌面鼠标滚轮向顶端滚动会加载更早的消息', (tester) async {
    final app = seed();
    app.debugSeedMessages(c2c.id, page(11, 20));
    app.debugHistoryState(c2c.id).hasMoreOlder = true;
    final requestedBefore = <int>[];
    app.debugOlderPageLoader = (cid, beforeSeq, limit) async {
      requestedBefore.add(beforeSeq);
      return HistoryPage(messages: page(1, 10), hasMoreOlder: false, paged: true, maxSeq: 10);
    };
    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();

    await tester.sendEventToBinding(PointerScrollEvent(
      position: tester.getCenter(find.byType(ListView)),
      scrollDelta: const Offset(0, -600),
    ));
    await tester.pumpAndSettle();

    expect(requestedBefore, [11]);
    expect(itemCount(tester), 21);
  });

  testWidgets('历史未撑满视口时，顶部提示可以直接点开', (tester) async {
    final app = seed();
    app.debugSeedMessages(c2c.id, page(11, 11));
    app.debugHistoryState(c2c.id).hasMoreOlder = true;
    final requestedBefore = <int>[];
    app.debugOlderPageLoader = (cid, beforeSeq, limit) async {
      requestedBefore.add(beforeSeq);
      return HistoryPage(messages: page(1, 10), hasMoreOlder: false, paged: true, maxSeq: 10);
    };
    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('上滑或点击加载更早的消息'));
    await tester.pumpAndSettle();

    expect(requestedBefore, [11]);
    expect(itemCount(tester), 12);
  });

  testWidgets('更早一页失败时给出可重试入口，重试后恢复', (tester) async {
    final app = seed();
    app.debugSeedMessages(c2c.id, page(11, 20));
    app.debugHistoryState(c2c.id).hasMoreOlder = true;

    var attempt = 0;
    // 用抛异常模拟网络错误：loadOlderMessages 会兜住并挂到 olderError 上。
    app.debugOlderPageLoader = (cid, beforeSeq, limit) async {
      attempt++;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (attempt == 1) throw StateError('boom');
      return HistoryPage(messages: page(1, 10), hasMoreOlder: false, paged: true, maxSeq: 10);
    };

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 300));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();

    expect(app.olderMessagesError(c2c.id), isNotNull);
    final retry = find.text('加载更早的消息失败，点此重试');
    expect(retry, findsOneWidget);

    await tester.tap(retry);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(attempt, 2);
    expect(app.hasOlderMessages(c2c.id), isFalse);
    expect(itemCount(tester), 21);
  });
}
