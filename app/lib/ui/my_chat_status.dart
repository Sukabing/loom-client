import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/longing_status.dart';

enum _StatusAction { connection, disconnect }

class MyChatStatus extends StatefulWidget {
  const MyChatStatus({
    super.key,
    required this.account,
    required this.id,
    this.longing,
  });

  final String account;
  final String id;
  final LongingStatus? longing;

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
    final longing = widget.longing;
    try {
      if (longing?.connected == true) {
        try {
          await longing!.refresh();
        } catch (_) {
          // Keep the last successful read and leave connection settings available.
        }
      }
      if (!mounted) return;
      var next = _short(longing?.connected == true ? longing!.task : previous);
      final result = await showDialog<Object>(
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
            if (longing != null)
              TextButton(
                onPressed: () =>
                    Navigator.pop(context, _StatusAction.connection),
                child: Text(longing.connected ? 'Longing 连接' : '连接 Longing'),
              ),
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
      if (result == _StatusAction.connection) {
        await _configure(longing!);
        return;
      }
      if (result is! String) return;
      if (longing?.connected == true) {
        await longing!.save(_short(result));
        return;
      }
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

  Future<void> _configure(LongingStatus longing) async {
    var address = '';
    var token = '';
    final result = await showDialog<Object>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('连接 Longing'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('连接后，编辑和清空会写入该 Longing 实例的手动任务。令牌仅保留在本次登录中。'),
              TextField(
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Longing 地址',
                  hintText: 'http://127.0.0.1:3080/dsh-longing',
                ),
                onChanged: (value) => address = value,
              ),
              TextField(
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: '面板令牌'),
                onChanged: (value) => token = value,
              ),
            ],
          ),
        ),
        actions: [
          if (longing.connected)
            TextButton(
              onPressed: () => Navigator.pop(context, _StatusAction.disconnect),
              child: const Text('断开'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, (address, token)),
            child: const Text('连接'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (result == _StatusAction.disconnect) {
      longing.disconnect();
    } else if (result is (String, String)) {
      try {
        await longing.connect(result.$1, result.$2);
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                error is FormatException
                    ? error.message
                    : 'Longing 连接失败，请检查地址和令牌',
              ),
            ),
          );
        }
      }
    }
  }

  String _short(String value) => value.characters.take(_maxLength).toString();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _prefs,
      builder: (context, snapshot) {
        final prefs = snapshot.data;
        final longing = widget.longing;
        Widget button(BuildContext context, Widget? child) {
          final local = _displayedStatus ?? prefs?.getString(_storageKey) ?? '';
          final status = _short(
            longing?.connected == true ? longing!.task : local,
          );
          return Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: prefs == null || _editing ? null : () => _edit(prefs),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                status.isEmpty
                    ? '${widget.id} · 设置状态'
                    : '${widget.id} · $status',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          );
        }

        return longing == null
            ? button(context, null)
            : ListenableBuilder(listenable: longing, builder: button);
      },
    );
  }
}
