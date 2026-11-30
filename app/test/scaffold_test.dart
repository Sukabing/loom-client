import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';

/// 为什么单独测这个：群设置页曾经整块变灰 —— 资料卡下面所有内容都看不见，
/// 看起来像"群里没有任何功能"。
///
/// 原因是 ListTile / IconButton 是 Material 组件，而 FScaffold 不提供 Material 祖先。
/// 缺它时这些 widget build 失败，**release 构建把失败的子树画成灰块**（debug 下才是红屏），
/// 所以真机上看到的是"一片灰"，而不是一条报错。
void main() {
  Widget host(Widget child) => MaterialApp(
        theme: ThemeData(useMaterial3: true),
        builder: (context, c) => FTheme(
          data: FThemes.zinc.light,
          child: c ?? const SizedBox.shrink(),
        ),
        home: child,
      );

  Widget materialWidgets() => ListView(
        children: [
          const ListTile(
            leading: Icon(Icons.person_add_alt),
            title: Text('邀请好友进群'),
            trailing: Icon(Icons.chevron_right),
          ),
          ListTile(
            leading: const Icon(Icons.tag),
            title: const Text('群号'),
            trailing: IconButton(
              icon: const Icon(Icons.more_horiz),
              onPressed: () {},
            ),
          ),
        ],
      );

  testWidgets('对照组：FScaffold 里直接放 ListTile 会 build 失败（这就是灰块的成因）', (tester) async {
    await tester.pumpWidget(host(FScaffold(child: materialWidgets())));
    // 缺 Material 祖先 → 抛 "No Material widget found"
    expect(tester.takeException(), isNotNull);
  });

  testWidgets('包一层透明 Material 之后一切正常', (tester) async {
    await tester.pumpWidget(host(FScaffold(
      child: Material(type: MaterialType.transparency, child: materialWidgets()),
    )));
    expect(tester.takeException(), isNull);
    expect(find.text('邀请好友进群'), findsOneWidget);
    expect(find.text('群号'), findsOneWidget);
  });
}
