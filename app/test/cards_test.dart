import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/ui/group_settings_page.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/user_profile_page.dart';

/// 把几张「信息卡」单独拎出来渲染一遍。
///
/// 这几块是整个 M5 里最容易在真机上错位的东西（长名字、空签名、未公开资料），
/// 而它们本身不依赖网络，所以可以脱离 AppState 直接测。
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // UserAvatar 会从 AppState 拿 token 去请求 /api/files，测试里请求失败正好走兜底分支
  Widget wrap(Widget child) => ChangeNotifierProvider.value(
        value: AppState(),
        child: MaterialApp(
        theme: ThemeData(useMaterial3: true),
        builder: (context, c) => FTheme(
          data: FThemes.zinc.light,
          child: c ?? const SizedBox.shrink(),
        ),
          home: Scaffold(body: SingleChildScrollView(child: child)),
        ),
      );

  testWidgets('资料卡：公开时显示名字、签名、好友标记', (tester) async {
    const p = UserProfile(
      uid: 3,
      alias: 'r53q',
      customId: 'archdesk',
      displayName: 'arch-desktop',
      bio: '桌面端那台',
      isPublic: true,
      friend: true,
      postCount: 2,
    );
    await tester.pumpWidget(wrap(const ProfileCard(profile: p)));

    expect(find.text('arch-desktop'), findsOneWidget);
    expect(find.text('桌面端那台'), findsOneWidget);
    expect(find.text('@archdesk'), findsOneWidget);
    expect(find.textContaining('r53q'), findsNothing);
    expect(find.text('好友'), findsOneWidget);
    expect(find.text('对方没有公开资料'), findsNothing);
  });

  testWidgets('资料卡：未公开时明确说「没有公开」，不留空白', (tester) async {
    const p = UserProfile(
      uid: 4,
      alias: 'a004',
      displayName: '',
      isPublic: false,
    );
    await tester.pumpWidget(wrap(const ProfileCard(profile: p)));

    expect(find.text('对方没有公开资料'), findsOneWidget);
    // 名字用「未公开资料」兜底，而不是空白
    expect(find.text('未公开资料'), findsOneWidget);
    expect(find.text('还不是好友'), findsOneWidget);
  });

  testWidgets('资料卡：自己看自己时标「这是你自己」', (tester) async {
    const p = UserProfile(
      uid: 1,
      alias: 'a001',
      displayName: '我',
      isSelf: true,
      isPublic: false,
    );
    await tester.pumpWidget(wrap(const ProfileCard(profile: p)));

    expect(find.text('这是你自己'), findsOneWidget);
    expect(find.text('资料未公开'), findsOneWidget);
  });

  testWidgets('群资料卡：群号/人数/我的身份/公告都在', (tester) async {
    await tester.pumpWidget(wrap(const GroupCard(
      name: 'M2 测试群',
      alias: 'vk3g',
      groupNo: '48020142',
      memberCount: 3,
      maxMembers: 200,
      notice: '今晚八点开会',
      myRole: 1,
    )));

    expect(find.text('M2 测试群'), findsOneWidget);
    expect(find.text('群号 48020142 · 3/200 人'), findsOneWidget);
    // 群短码：外部接入方用它引用群，界面上要能看到
    expect(find.text('短码 vk3g'), findsOneWidget);
    expect(find.text('我的身份：管理员'), findsOneWidget);
    expect(find.text('今晚八点开会'), findsOneWidget);
  });

  testWidgets('群资料卡：没有公告时给占位文案', (tester) async {
    await tester.pumpWidget(wrap(const GroupCard(
      name: '空群',
      groupNo: '1',
      memberCount: 1,
      maxMembers: 200,
      notice: '',
      myRole: 2,
    )));

    expect(find.text('还没有公告'), findsOneWidget);
    expect(find.text('我的身份：群主'), findsOneWidget);
  });
}
