import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/data/api.dart';
import 'package:loom/ui/chat_search_page.dart';

class _SearchApi extends Api {
  final requests = <(String, String, bool, int?)>[];

  @override
  Future<ApiResult> searchMessages(
    String cid,
    String text, {
    required bool attachments,
    int? before,
  }) async {
    requests.add((cid, text, attachments, before));
    return ApiResult.success({
      'messages': [
        {
          'id': 21,
          'seq': before == null ? 27 : 11,
          'kind': attachments ? 5 : 1,
          'content': attachments
              ? '{"file_id":"f_a","name":"报告.pdf"}'
              : '旧聊天记录',
        },
      ],
      'has_more': before == null,
    });
  }
}

void main() {
  testWidgets('切换附件搜索并从分页结果返回消息序号', (tester) async {
    final api = _SearchApi();
    int? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                selected = await Navigator.of(context).push<int>(
                  MaterialPageRoute(
                    builder: (_) => ChatSearchPage(api: api, cid: 'chat'),
                  ),
                );
              },
              child: const Text('打开搜索'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '历史');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('旧聊天记录'), findsOneWidget);
    await tester.tap(find.text('附件'));
    await tester.pumpAndSettle();
    expect(find.text('[附件] 报告.pdf'), findsOneWidget);
    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(api.requests, [
      ('chat', '历史', false, null),
      ('chat', '历史', true, null),
      ('chat', '历史', true, 27),
    ]);
    await tester.tap(find.text('[附件] 报告.pdf').last);
    await tester.pumpAndSettle();
    expect(selected, 11);
  });
}
