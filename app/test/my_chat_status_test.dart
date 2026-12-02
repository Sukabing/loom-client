import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/ui/my_chat_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('edits, clears, and isolates chat status by account', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});

    Future<void> showAccount(String account) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyChatStatus(
              key: ValueKey(account),
              account: account,
              id: account,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await showAccount('alice');
    await tester.tap(find.text('alice · 设置状态'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '👨‍👩‍👧‍👦一二三四五六七八九十');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('alice · 👨‍👩‍👧‍👦一二三四五六七八九'), findsOneWidget);

    await showAccount('bob');
    expect(find.text('bob · 设置状态'), findsOneWidget);

    await showAccount('alice');
    await tester.tap(find.text('alice · 👨‍👩‍👧‍👦一二三四五六七八九'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('alice · 设置状态'), findsOneWidget);
  });
}
