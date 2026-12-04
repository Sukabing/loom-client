import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/data/models.dart';
import 'package:loom/state/app_state.dart';
import 'package:loom/ui/settings_page.dart';

/// 设置页的冒烟测试。
///
/// 不联网络：直接给 AppState 塞一个 Me，页面只做渲染。
/// 目的是抓住「忘记 import / 组件参数写错 / 主题没套上」这类上线前才发现的错，
/// 而不是测业务逻辑。
void main() {
  // setThemeMode 会写 shared_preferences；测试环境没有实现，
  // 不 mock 的话 await 会挂住并留下 pending timer。
  setUp(() { SharedPreferences.setMockInitialValues({}); });

  Widget wrap(AppState app, {Brightness brightness = Brightness.light}) {
    return ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: ThemeData(useMaterial3: true, brightness: brightness),
        builder: (context, child) => FTheme(
          data: brightness == Brightness.dark ? FThemes.zinc.dark : FThemes.zinc.light,
          child: child ?? const SizedBox.shrink(),
        ),
        home: const SettingsPage(),
      ),
    );
  }

  AppState seed({String bio = '这是我的签名', String avatar = '', String customId = 'alice'}) {
    final app = AppState();
    app.me = Me(
      uid: 1,
      alias: 'a001',
      customId: customId,
      displayName: '测试用户',
      avatar: avatar,
      bio: bio,
      deviceName: 'DSH Harness',
      platform: 'linux',
      status: 1,
    );
    app.themeMode = ThemeMode.system;
    return app;
  }

  testWidgets('设置页渲染出资料、外观、账号三块', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    expect(find.text('设置'), findsOneWidget);
    expect(find.text('测试用户'), findsWidgets);
    expect(find.text('@alice'), findsWidgets);
    expect(find.text('账号 ID'), findsOneWidget);
    expect(find.text('这是我的签名'), findsWidgets);

    // 外观：三档都在
    // 列表是懒构建的（ListView 只有视口 + cacheExtent 内的条目会挂载），
    // 先滚到外观再断言 —— 不再是"刚好在首屏"的页面了。
    await tester.scrollUntilVisible(
      find.text('跟随系统'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('跟随系统'), findsOneWidget);
    expect(find.text('浅色'), findsOneWidget);
    expect(find.text('深色'), findsOneWidget);

    // 账号和退出按钮在列表下方，ListView 懒构建，先滚过去
    await tester.scrollUntilVisible(
      find.text('UID'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('UID'), findsOneWidget);
    expect(find.text('本机设备'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('退出登录'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('退出登录'), findsOneWidget);
  });

  testWidgets('未领取账号 ID 时明确提示，不显示旧短码', (tester) async {
    final app = seed(customId: '');
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    expect(find.text('未设置账号 ID'), findsWidgets);
    expect(find.textContaining('a001'), findsNothing);
  });

  testWidgets('没有签名时显示占位文案', (tester) async {
    final app = seed(bio: '');
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    expect(find.text('还没写'), findsOneWidget);
  });

  testWidgets('有头像时不崩（http 图在测试里会走 errorBuilder）', (tester) async {
    final app = seed(avatar: 'f_TEST');
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();
    // 图拉不到 → 落到首字兜底，页面仍然完整
    expect(find.text('测试用户'), findsWidgets);
  });

  testWidgets('深色主题下能渲染', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app, brightness: Brightness.dark));
    await tester.pumpAndSettle();
    expect(find.text('设置'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('深色'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('深色'), findsOneWidget);
  });

  testWidgets('切换主题会写进 AppState', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('深色'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('深色'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();

    expect(app.themeMode, ThemeMode.dark);
  });

  testWidgets('托盘开关更新原生窗口行为和本地偏好', (tester) async {
    const channel = MethodChannel('loom/desktop');
    final messenger = tester.binding.defaultBinaryMessenger;
    final changes = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setCloseToTray');
      changes.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final app = seed();
    await tester.pumpWidget(wrap(app));
    final title = find.text('关闭窗口时隐藏到系统托盘');
    final scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(title, 200, scrollable: scrollable);
    final tile = find.ancestor(of: title, matching: find.byType(FTile));
    final toggle = find.descendant(of: tile, matching: find.byType(FSwitch));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();

    expect(app.closeToTray, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(app.closeToTray, isTrue);
    expect(changes, [true]);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('close_to_tray'), isTrue);
  }, skip: !AppState.supportsCloseToTray);

  testWidgets('回车发送开关：默认关，点一下写进 AppState 和本地偏好', (tester) async {
    final app = seed();
    await tester.pumpWidget(wrap(app));
    await tester.pumpAndSettle();

    expect(app.enterToSend, isFalse);
    await tester.scrollUntilVisible(
      find.text('回车发送消息'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    final tile = find.ancestor(
      of: find.text('回车发送消息'),
      matching: find.byType(FTile),
    );
    final toggle = find.descendant(of: tile, matching: find.byType(FSwitch));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(app.enterToSend, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('enter_to_send'), isTrue);
  });
}
