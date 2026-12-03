import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/data/api.dart';
import 'package:loom/data/presence.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/chat_header.dart';
import 'package:loom/ui/chat_page.dart';

class _ProfileApi extends Api {
  final requestedUids = <int?>[];
  bool public = true;

  @override
  Future<ApiResult> userProfile({int? uid, String? alias}) async {
    requestedUids.add(uid);
    return ApiResult.success({
      'uid': uid, 'custom_id': 'angel-id', 'bio': '在睡觉', 'public': public,
    });
  }

  @override
  Future<ApiResult> peerOnline(int uid) async => ApiResult.success({
    'uid': uid,
    'state': 'online',
  });
}

class _SignedInApp extends AppState {
  final profileApi = _ProfileApi();

  @override
  Api get api => profileApi;

  @override
  String get notificationAccount => 'test-account';
}

/// 私聊头部三种状态 + 群聊不显示。
///
/// 在线状态是一行小字，最容易在「改布局」时被顺手删掉；而它一旦错了，
/// 用户会拿"在线"去等一条根本不会回的回复。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Widget wrap(Widget child) => MaterialApp(
        theme: ThemeData(useMaterial3: true),
        builder: (context, c) => FTheme(
          data: FThemes.zinc.light,
          child: Material(child: c ?? const SizedBox.shrink()),
        ),
        home: Scaffold(body: Center(child: child)),
      );

  Future<void> pumpHeader(WidgetTester tester, PeerPresence? presence) =>
      tester.pumpWidget(wrap(ChatHeaderTitle(
        title: 'arch-desktop',
        subtitle: 'r53q',
        presence: presence,
        onTap: () {},
      )));

  testWidgets('在线：显示绿点旁的「在线」，短码仍在', (tester) async {
    await pumpHeader(tester, PeerPresence.online);
    expect(find.text('arch-desktop'), findsOneWidget);
    expect(find.text('r53q'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('离线'), findsNothing);
    expect(find.text('状态未知'), findsNothing);
  });

  testWidgets('离线：显示「离线」，不冒充在线', (tester) async {
    await pumpHeader(tester, PeerPresence.offline);
    expect(find.text('离线'), findsOneWidget);
    expect(find.text('在线'), findsNothing);
  });

  testWidgets('未知：显示「状态未知」（失败 / 非 200 / 字段缺失都归这里）', (tester) async {
    await pumpHeader(tester, PeerPresence.unknown);
    expect(find.text('状态未知'), findsOneWidget);
    expect(find.text('在线'), findsNothing);
    expect(find.text('离线'), findsNothing);
  });

  testWidgets('presence 为 null（群聊 / 无 peer uid）：不显示任何状态文案', (tester) async {
    await pumpHeader(tester, null);
    expect(find.text('r53q'), findsOneWidget);
    expect(find.text('在线'), findsNothing);
    expect(find.text('离线'), findsNothing);
    expect(find.text('状态未知'), findsNothing);
  });

  testWidgets('群聊聊天页头部不出现在线状态', (tester) async {
    final app = AppState();
    app.me = const Me(
      uid: 1,
      alias: 'a001',
      displayName: '我',
      deviceName: 'd',
      platform: 'linux',
      status: 1,
    );
    addTearDown(app.dispose);

    const group = Conversation(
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

    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: ThemeData(useMaterial3: true),
        builder: (context, c) => FTheme(
          data: FThemes.zinc.light,
          child: Material(child: c ?? const SizedBox.shrink()),
        ),
        home: const ChatPage(conversation: group),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('M2 测试群'), findsWidgets);
    expect(find.text('状态未知'), findsNothing);
    expect(find.text('在线'), findsNothing);
    expect(find.text('离线'), findsNothing);
  });

  testWidgets('标题栏显示对方状态，输入框上方显示可编辑的我的状态', (tester) async {
    final app = _SignedInApp();
    addTearDown(app.dispose);
    SharedPreferences.setMockInitialValues({'chat_status_test-account': '在写歌'});
    const conversation = Conversation(
      id: 'c2c_angel',
      peerUid: 42,
      peerAlias: '',
      peerName: 'angel',
      lastText: '',
      lastTime: 0,
      lastSeq: 0,
    );
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: app,
      child: wrap(const ChatPage(conversation: conversation)),
    ));
    await tester.pumpAndSettle();

    final header = find.byType(ChatHeaderTitle);
    final status = find.descendant(of: header, matching: find.text('在睡觉'));
    final id = find.descendant(of: header, matching: find.text('@angel-id'));
    expect(find.text('请先设置账号 ID'), findsNothing);
    expect(status, findsOneWidget);
    expect(app.profileApi.requestedUids, [42]);
    expect(find.text('连接对方状态'), findsNothing);
    expect(id, findsOneWidget);
    expect(tester.getCenter(status).dy, closeTo(tester.getCenter(id).dy, 1));
    expect(tester.getCenter(status).dx, greaterThan(tester.getCenter(id).dx));
    final myStatus = find.text('在写歌');
    expect(find.descendant(of: header, matching: myStatus), findsNothing);
    expect(tester.getCenter(myStatus).dy, lessThan(tester.getCenter(find.byType(TextField)).dy));
    await tester.tap(myStatus);
    await tester.pumpAndSettle();
    expect(find.text('编辑我的状态'), findsOneWidget);
    expect(find.text('在睡觉'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    app.profileApi.public = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(status, findsNothing);
    expect(id, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
