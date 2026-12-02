import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MyChatStatus extends StatefulWidget {
  const MyChatStatus({super.key, required this.account, this.id});

  final String account;
  final String? id;

  @override
  State<MyChatStatus> createState() => _MyChatStatusState();
}

class _MyChatStatusState extends State<MyChatStatus> {
  static const _maxLength = 10;
  String get _storageKey => 'chat_status_${widget.account}';
  late final _prefs = SharedPreferences.getInstance();
  bool _editing = false;
  String? _displayedStatus;

  Future<void> _edit(SharedPreferences prefs) async {
    setState(() => _editing = true);
    final previous = _displayedStatus ?? prefs.getString(_storageKey) ?? '';
    try {
      var next = _short(previous);
      final result = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('编辑我的状态'),
          content: TextFormField(
            initialValue: next,
            autofocus: true,
            maxLength: _maxLength,
            inputFormatters: [FilteringTextInputFormatter.singleLineFormatter],
            decoration: const InputDecoration(hintText: '例如：在吃饭'),
            onChanged: (value) => next = value,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, ''),
              child: const Text('清空'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, next.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (!mounted || result == null) return;
      final saved = result.isEmpty
          ? await prefs.remove(_storageKey)
          : await prefs.setString(_storageKey, result);
      if (!saved) throw StateError('保存失败');
      _displayedStatus = result;
    } catch (_) {
      _displayedStatus = previous;
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('状态保存失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  String _short(String value) => value.characters.take(_maxLength).toString();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _prefs,
      builder: (context, snapshot) {
        final prefs = snapshot.data;
        final status = _short(
          _displayedStatus ?? prefs?.getString(_storageKey) ?? '',
        );
        final label = status.isEmpty ? '设置状态' : status;
        return Align(
          alignment: Alignment.centerLeft,
          child: Tooltip(
            message: '编辑我的状态',
            child: TextButton(
              onPressed: prefs == null || _editing ? null : () => _edit(prefs),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                widget.id == null ? label : '${widget.id} · $label',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        );
      },
    );
  }
}
