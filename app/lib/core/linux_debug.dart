import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../state/app_state.dart';
import 'diagnostics.dart';

class LinuxDebug {
  LinuxDebug(this.app, this.openConversation);

  final AppState app;
  final bool Function(String) openConversation;
  Timer? _timer;
  bool _polling = false;
  String? _active;

  void start() {
    final path = Platform.environment['LOOM_DEBUG_MAILBOX'];
    if (!Platform.isLinux || path == null || path.isEmpty) return;
    final dir = Directory(path);
    if (!dir.existsSync()) return;
    final ready = File('$path/ready');
    ready.writeAsStringSync(pid.toString());
    _timer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!_polling) unawaited(_poll(dir));
    });
  }

  void stop() {
    _timer?.cancel();
    final path = Platform.environment['LOOM_DEBUG_MAILBOX'];
    if (path == null) return;
    final ready = File('$path/ready');
    if (ready.existsSync() && ready.readAsStringSync() == pid.toString()) {
      ready.deleteSync();
    }
  }

  Future<void> _poll(Directory dir) async {
    _polling = true;
    try {
      for (final file in dir.listSync(followLinks: false).whereType<File>()) {
        final name = file.uri.pathSegments.last;
        if (!RegExp(r'^[a-f0-9]{32}\.request$').hasMatch(name)) continue;
        final id = name.substring(0, 32);
        final source = await file.readAsString();
        await file.delete();
        unawaited(_respond(dir, id, source));
      }
    } on FileSystemException {
      // The MCP process may expire a request while the app is polling.
    } finally {
      _polling = false;
    }
  }

  Future<void> _respond(Directory dir, String id, String source) async {
    Map<String, Object?> result;
    try {
      final request = jsonDecode(source) as Map<String, dynamic>;
      final action = request['action'];
      if (action == 'status' || action == 'diagnostics') {
        result = await _dispatch(request);
      } else if (_active != null) {
        result = {'ok': false, 'error': 'Loom is already running a diagnostic operation', 'active': _active};
      } else {
        _active = action is String ? action : 'unknown';
        final operation = _dispatch(request).whenComplete(() {
          _active = null;
        });
        try {
          result = await operation.timeout(const Duration(seconds: 30));
        } on TimeoutException {
          result = {'ok': false, 'error': 'Operation timed out', 'diagnostics': Diagnostics.export()};
        }
      }
    } catch (error) {
      result = {'ok': false, 'error': error.runtimeType.toString(), 'diagnostics': Diagnostics.export()};
    }
    try {
      final pending = File('${dir.path}/$id.pending');
      await pending.writeAsString(jsonEncode(result));
      await pending.rename('${dir.path}/$id.reply');
    } on FileSystemException {
      // The debug directory can disappear while Loom is shutting down.
    }
  }

  Future<Map<String, Object?>> _dispatch(Map<String, dynamic> request) async {
    final action = request['action'];
    if (action == 'diagnostics') return {'ok': true, 'diagnostics': Diagnostics.export()};
    if (action == 'status') {
      return {
        'ok': true,
        'connected': app.online,
        'connection': app.conn.name,
        'websocket': app.wsState.name,
        'signedIn': app.loggedIn,
        'cacheOpen': app.db.isOpen,
        'active': _active,
        'conversations': app.conversations.map((c) => {
          'id': c.id,
          'group': c.isGroup,
          'unread': c.unread,
          'latestSeq': c.lastSeq,
        }).toList(),
      };
    }
    if (!app.loggedIn) return {'ok': false, 'error': 'Sign in to Loom first'};
    if (action == 'refresh') {
      await app.refreshAfterResume();
      return _dispatch({'action': 'status'});
    }
    final cid = request['cid'];
    if (cid is! String || !app.conversations.any((c) => c.id == cid)) {
      return {'ok': false, 'error': 'Choose an existing conversation from status'};
    }
    if (action == 'open') return {'ok': openConversation(cid)};
    if (action == 'history') {
      final error = await app.loadMessages(cid);
      final messages = app.messagesOf(cid);
      return {
        'ok': error == null,
        if (error != null) 'error': error,
        'count': messages.length,
        'latest': messages.reversed.take(8).map((m) => {
          'seq': m.seq,
          'state': m.state.name,
          'mine': m.fromUid == app.me?.uid,
        }).toList(),
      };
    }
    if (action == 'send_probe') {
      final error = await app.send(cid, 'Loom 调试探针 ${request['probe']}');
      return {'ok': error == null, if (error != null) 'error': error};
    }
    return {'ok': false, 'error': 'Unsupported action'};
  }
}
