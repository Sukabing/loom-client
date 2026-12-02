import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/chat_page.dart';

/// 聊天页输入框的组件测试：实体键盘 Enter / Shift+Enter / 输入法组合态。
class _RecordingApp extends AppState {
  final List<String> sent = [];

  @override
  Future<String?> send(
    String cid,
    String text, {
    List<int> mentions = const [],
    int? replyTo,
    String? quote,
  }) async {
    sent.add(text);
    return null;
  }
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

  _RecordingApp seed({required bool enterToSend}) {
    final app = _RecordingApp();
    app.me = const Me(
      uid: 1,
      alias: 'a001',
      displayName: '我',
      deviceName: 'd',
      platform: 'linux',
      status: 1,
    );
    app.enterToSend = enterToSend;
    app.debugSeedMessages(c2c.id, [
      ChatMessage(
        clientMsgId: 'cm-1',
        serverId: 1,
        cid: c2c.id,
        seq: 1,
        fromUid: 3,
        content: '在的',
        createdAt: 1700000000000,
        state: MsgState.sent,
      ),
    ]);
    return app;
  }

  testWidgets('开关关闭时 Enter 不发送（保持换行）', (tester) async {
    final app = seed(enterToSend: false);
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '你好');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(app.sent, isEmpty);
  });

  testWidgets('表情面板可直达独立管理页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(wrap(seed(enterToSend: false)));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.sentiment_satisfied_alt_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('管理表情包'));
    await tester.pumpAndSettle();

    expect(find.text('浏览在线表情包'), findsOneWidget);
    expect(find.text('导入'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('开关开启时 Enter 发送，输入框清空', (tester) async {
    final app = seed(enterToSend: true);
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '你好');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(app.sent, ['你好']);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
  });

  testWidgets('Shift+Enter 不发送', (tester) async {
    final app = seed(enterToSend: true);
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '第一行');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    expect(app.sent, isEmpty);
  });

  testWidgets('中文输入法组合态下 Enter 不发送', (tester) async {
    final app = seed(enterToSend: true);
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'ni');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    ));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(app.sent, isEmpty);
  });

  testWidgets('空消息 Enter 不发送', (tester) async {
    final app = seed(enterToSend: true);
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(app.sent, isEmpty);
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
