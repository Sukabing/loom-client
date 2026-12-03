import 'package:flutter/material.dart';

import '../data/api.dart';
import '../data/history.dart';
import '../data/models.dart';

class ChatSearchPage extends StatefulWidget {
  const ChatSearchPage({super.key, required this.api, required this.cid});

  final Api api;
  final String cid;

  @override
  State<ChatSearchPage> createState() => _ChatSearchPageState();
}

class _ChatSearchPageState extends State<ChatSearchPage> {
  final _query = TextEditingController();
  List<ChatMessage> _matches = [];
  bool _attachments = false;
  bool _searched = false;
  bool _loading = false;
  bool _more = false;
  String? _error;
  int _request = 0;

  Future<void> _search({bool more = false}) async {
    final term = _query.text.trim();
    if (term.isEmpty && !_attachments) return;
    final request = ++_request;
    final before = more ? _matches.last.seq : null;
    setState(() {
      _searched = true;
      _loading = true;
      _error = null;
      if (!more) {
        _matches = [];
        _more = false;
      }
    });
    final result = await widget.api.searchMessages(
      widget.cid,
      term,
      attachments: _attachments,
      before: before,
    );
    if (!mounted || request != _request) return;
    setState(() {
      _loading = false;
      if (!result.ok || result.data == null) {
        _error = result.statusCode == 404
            ? '当前服务器暂不支持聊天搜索'
            : result.message ?? '搜索失败，请重试';
        return;
      }
      final page = HistoryPage.parse(result.data!);
      _matches = [..._matches, ...page.messages];
      _more = page.hasMoreOlder && page.messages.isNotEmpty;
    });
  }

  void _reset() {
    _request++;
    _matches = [];
    _searched = false;
    _loading = false;
    _more = false;
    _error = null;
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('搜索当前聊天')),
      body: SafeArea(
        child: Column(
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('聊天记录')),
                ButtonSegment(value: true, label: Text('附件')),
              ],
              selected: {_attachments},
              onSelectionChanged: (value) {
                setState(() {
                  _attachments = value.first;
                  _reset();
                });
                _search();
              },
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: TextField(
                controller: _query,
                maxLength: 100,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => _search(),
                onChanged: (_) => setState(_reset),
                decoration: InputDecoration(
                  labelText: _attachments ? '文件名或说明，留空浏览全部附件' : '消息关键词',
                  suffixIcon: IconButton(
                    tooltip: '搜索',
                    onPressed: () => _search(),
                    icon: const Icon(Icons.search),
                  ),
                ),
              ),
            ),
            if (_loading) const LinearProgressIndicator(),
            Expanded(
              child: ListView(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                children: [
                  if (_searched &&
                      !_loading &&
                      _error == null &&
                      _matches.isEmpty)
                    const Center(child: Text('没有找到匹配结果')),
                  for (final match in _matches)
                    ListTile(
                      leading: _attachments
                          ? Icon(
                              match.kind == MsgKind.image
                                  ? Icons.image_outlined
                                  : Icons.attach_file,
                            )
                          : null,
                      title: Text(
                        match.displayText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        MaterialLocalizations.of(context).formatShortDate(
                          DateTime.fromMillisecondsSinceEpoch(match.createdAt),
                        ),
                      ),
                      onTap: () => Navigator.pop(context, match.seq),
                    ),
                  if (_error case final error?)
                    ListTile(
                      title: Text(error),
                      trailing: TextButton(
                        onPressed: () => _search(more: _matches.isNotEmpty),
                        child: const Text('重试'),
                      ),
                    )
                  else if (_more && !_loading)
                    TextButton(
                      onPressed: () => _search(more: true),
                      child: const Text('加载更多'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
