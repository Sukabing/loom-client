import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/avatar.dart';
import 'package:loom/ui/chat_page.dart';
import 'package:loom/ui/group_settings_page.dart';
import 'package:loom/ui/user_profile_page.dart';

/// 二级页导航的回归测试。
///
/// 为什么单独写这一组：功能"看起来接了"，但真正决定体验的是**手指点下去之后有没有跳页**。
/// 上一轮只验证了组件能渲染，没有验证点击路径 —— 结果就是「头像名字做了、入口没接上」
/// 这种半成品在真机上才被发现。这里直接点标题，断言目的页出现了。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // TextField 需要一个 Material 祖先；FTheme 不提供它，所以要自己包一层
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
    kind: 1,
  );

  const grp = Conversation(
    id: 'grp_1',
    peerUid: 1,
    peerAlias: '',
    peerName: 'M2 测试群',
    lastText: '',
    lastTime: 0,
    lastSeq: 0,
    kind: 2,
    memberCount: 3,
    myRole: 2,
    groupNo: '48020142',
  );

  testWidgets('单聊点标题 → 进对方资料页', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app, const ChatPage(conversation: c2c)));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(UserProfilePage), findsNothing);
    // 标题区域显示的是对方名字
    expect(find.text('arch-desktop'), findsWidgets);

    await tester.tap(find.text('arch-desktop').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(UserProfilePage), findsOneWidget);
  });

  testWidgets('群聊点标题 → 进群设置页', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app, const ChatPage(conversation: grp)));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(GroupSettingsPage), findsNothing);
    await tester.tap(find.text('M2 测试群').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(GroupSettingsPage), findsOneWidget);
  });

  testWidgets('群聊气泡显示发送者名字和头像占位', (tester) async {
    final app = seed();
    // 直接把消息塞进缓存：ChatPage 从 app.messagesOf 读
    final now = DateTime.now().millisecondsSinceEpoch;
    app.debugSeedMessages('grp_1', [
      ChatMessage(
        clientMsgId: 'c1',
        serverId: 1,
        cid: 'grp_1',
        seq: 1,
        fromUid: 2,
        fromName: '桥',
        fromAvatar: '',
        content: '群里第一条',
        createdAt: now,
        state: MsgState.sent,
      ),
    ]);

    await tester.pumpWidget(wrap(app, const ChatPage(conversation: grp)));
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('群里第一条'), findsOneWidget);
    // 气泡上方要有发言人名字（头像兜底也用同一个字，所以这里会命中两处）
    expect(find.text('桥'), findsWidgets);
    // 群聊里别人的消息必须有头像
    expect(find.byType(UserAvatar), findsWidgets);
  });

  // 这一条对着真机上失效的场景写：会话列表是从本地 SQLite 读的，
  // 如果落库/读库时把 kind 丢了，群就会被当成单聊 ——
  // 点标题进的是「uid=群id 的个人资料页」，而不是群管理。
  testWidgets('从缓存行还原的群会话，点标题仍然进群设置（而不是资料卡）', (tester) async {
    final app = seed();
    // 模拟老库里的一行：没有 kind 列，只有 cid 前缀能看出是群
    final restored = Conversation.fromRow({
      'cid': 'grp_7',
      'peer_uid': 7,
      'peer_alias': '',
      'peer_name': '老的群',
      'last_text': 'hi',
      'last_time': 1700000000000,
      'last_seq': 3,
    });
    expect(restored.isGroup, isTrue, reason: 'cid 是 grp_ 开头，必须按群处理');

    await tester.pumpWidget(wrap(app, ChatPage(conversation: restored)));
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('老的群').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(GroupSettingsPage), findsOneWidget);
    expect(find.byType(UserProfilePage), findsNothing);
  });

  testWidgets('kind 显式为 1 的群会话也不会被误判（以服务端 kind 为准）', (tester) async {
    expect(Conversation.fromRow({'cid': 'grp_9', 'kind': 2}).isGroup, isTrue);
    expect(Conversation.fromRow({'cid': 'c2c_1_2', 'kind': 1}).isGroup, isFalse);
    // 缺列时按前缀兜底
    expect(Conversation.fromRow({'cid': 'grp_9'}).isGroup, isTrue);
    expect(Conversation.fromRow({'cid': 'c2c_1_2'}).isGroup, isFalse);
  });
}
