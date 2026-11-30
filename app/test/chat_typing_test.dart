import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/core/typing_reporter.dart';
import 'package:loom/data/ws.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/chat_page.dart';

/// 只记录帧、不碰 socket 的长连接替身。
class _FakeWs extends WsClient {
  _FakeWs() : super(token: 'tok', deviceId: 'dev');

  final List<(String, bool, int)> sent = [];

  @override
  bool sendTyping(String cid, bool typing, {int ttlMs = WsClient.typingTtlMs}) {
    sent.add((cid, typing, ttlMs));
    return true;
  }
}

/// 聊天页 → AppState 这一段接线：获焦真的会喊一声，离开页面真的会收尾。
class _TypingApp extends AppState {
  final List<(String, bool)> reports = [];

  @override
  bool sendTyping(String cid, bool typing, {int ttlMs = 8000}) {
    reports.add((cid, typing));
    return true;
  }

  @override
  Future<String?> send(
    String cid,
    String text, {
    List<int> mentions = const [],
    int? replyTo,
    String? quote,
  }) async =>
      null;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Widget wrap(AppState app) => ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true),
          builder: (context, child) => FTheme(
            data: FThemes.zinc.light,
            child: Material(child: child ?? const SizedBox.shrink()),
          ),
          home: const ChatPage(conversation: c2c),
        ),
      );

  _TypingApp seed() {
    final app = _TypingApp();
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

  testWidgets('输入框获焦后上报一次 true（空输入框也算）', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    expect(app.reports, isEmpty);

    await tester.showKeyboard(find.byType(TextField));
    await tester.pump();

    expect(app.reports, [(c2c.id, true)]);
  });

  testWidgets('离开页面补一条 false，且不重复发', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(TextField));
    await tester.pump();
    expect(app.reports, [(c2c.id, true)]);

    // 换成别的页面 = 聊天页 dispose
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(app.reports, [(c2c.id, true), (c2c.id, false)]);

    // 再 dispose 一次也不会有第三条（幂等）
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(app.reports.length, 2);
  });

  testWidgets('退到后台上报 false，离开页面不再重复', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(TextField));
    await tester.pump();

    // 前后台切换必须按框架的状态机逐个走（否则 AppLifecycleListener 会断言）：
    // resumed → inactive → hidden → paused，回来倒着走。
    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(app.reports, [(c2c.id, true), (c2c.id, false)]);

    for (final state in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    // 焦点还在，回前台重新点亮
    expect(app.reports.last, (c2c.id, true));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(app.reports.last, (c2c.id, false));
  });

  group('AppState 接线', () {
    test('合法会话转发给长连接，非法 cid 直接挡掉', () {
      final app = AppState();
      final fake = _FakeWs();
      app.ws = fake;

      expect(app.sendTyping('c2c_1_3', true), isTrue);
      expect(fake.sent, [('c2c_1_3', true, 8000)]);

      for (final bad in ['', ' c1', 'c 1', 'c1\n']) {
        expect(app.sendTyping(bad, true), isFalse, reason: 'cid=$bad');
      }
      expect(fake.sent.length, 1);

      // 离线（没有长连接）时也只是返回 false，不抛异常
      app.ws = null;
      expect(app.sendTyping('c2c_1_3', false), isFalse);
    });

    test('attach / detach 只摘自己挂上去的那个', () {
      final app = AppState();
      final mine = TypingReporter(send: (_, __, ___) {});
      final other = TypingReporter(send: (_, __, ___) {});

      app.attachTyping(mine);
      expect(app.activeTyping, same(mine));

      app.detachTyping(other);
      expect(app.activeTyping, same(mine));

      app.detachTyping(mine);
      expect(app.activeTyping, isNull);
    });
  });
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
