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
  final List<int?> recalled = [];

  @override
  Future<bool> recall(String cid, ChatMessage message) async {
    recalled.add(message.serverId);
    return true;
  }

  @override
  Future<String?> editMessage(ChatMessage message, String text) async {
    debugPrependMessages(message.cid, [
      ChatMessage(
        clientMsgId: message.clientMsgId,
        serverId: message.serverId,
        cid: message.cid,
        seq: message.seq,
        fromUid: message.fromUid,
        content: text,
        createdAt: message.createdAt,
        state: MsgState.sent,
        editedAt: 1,
      ),
    ]);
    return null;
  }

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

  Widget wrap(AppState app, {TargetPlatform? platform}) => ChangeNotifierProvider.value(
        value: app,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true, platform: platform),
          builder: (context, child) => FTheme(
            data: FThemes.zinc.light,
            child: FToaster(child: Material(child: child ?? const SizedBox.shrink())),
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

  testWidgets('手机长按标亮目标消息，撤回后保留草稿和输入焦点', (tester) async {
    final app = seed(enterToSend: false);
    app.debugPrependMessages(c2c.id, [
      ChatMessage(
        clientMsgId: 'own-message',
        serverId: 2,
        cid: c2c.id,
        seq: 2,
        fromUid: 1,
        content: '我的旧消息',
        createdAt: 1700000001000,
        state: MsgState.sent,
      ),
    ]);
    await tester.pumpWidget(wrap(app, platform: TargetPlatform.android));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '未发送的草稿');
    await tester.longPress(find.text('我的旧消息'));
    await tester.pumpAndSettle();

    final selected = find.byKey(const ValueKey('selected-message'));
    expect(
      find.descendant(of: selected, matching: find.text('我的旧消息')),
      findsOneWidget,
    );
    expect(find.text('编辑消息'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(find.text('撤回'));
    await tester.pumpAndSettle();
    expect(app.recalled, [2]);
    expect(selected, findsNothing);
    expect(find.text('未发送的草稿'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isTrue);
  });

  testWidgets('Android 输入框不进入系统导航栏安全区', (tester) async {
    tester.view.viewPadding = FakeViewPadding(bottom: 48 * tester.view.devicePixelRatio);
    addTearDown(tester.view.resetViewPadding);
    await tester.pumpWidget(wrap(seed(enterToSend: false), platform: TargetPlatform.android));
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(tester.view.physicalSize.height / tester.view.devicePixelRatio - 48));
  });

  testWidgets('编辑已发送的文本并显示已编辑标记', (tester) async {
    final app = seed(enterToSend: false);
    app.debugPrependMessages(c2c.id, [
      ChatMessage(
        clientMsgId: 'own-message',
        serverId: 2,
        cid: c2c.id,
        seq: 2,
        fromUid: 1,
        content: '原文',
        createdAt: 1700000001000,
        state: MsgState.sent,
      ),
    ]);
    await tester.pumpWidget(wrap(app, platform: TargetPlatform.android));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('原文'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑消息'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '改好的内容');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('改好的内容'), findsOneWidget);
    expect(find.text('已编辑'), findsOneWidget);
    expect(find.text('原文'), findsNothing);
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
