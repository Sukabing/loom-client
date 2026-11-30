import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications_windows/flutter_local_notifications_windows.dart';

enum NotificationPreview { notice, sender, message }

class MessageNotifications {
  static const _channel = MethodChannel('loom/notifications');
  static Future<FlutterLocalNotificationsWindows?>? _windows;
  static int _windowsNotificationId = 0;

  static bool get isSupported =>
      Platform.isAndroid || Platform.isLinux || Platform.isWindows;

  static Future<FlutterLocalNotificationsWindows?> _initializeWindows() async {
    final notifier = FlutterLocalNotificationsWindows();
    // Keep the Windows notification identity stable across ZIP releases.
    final ready = await notifier.initialize(
      settings: const WindowsInitializationSettings(
        appName: 'Loom',
        appUserModelId: 'dev.loom.chat',
        guid: '25e8a5d9-202d-4c43-abd0-194e05801792',
      ),
    );
    return ready ? notifier : null;
  }

  static Future<Map<String, Object?>> post({
    required String cid,
    required NotificationPreview preview,
    required String sender,
    required String message,
    bool test = false,
    int? sequence,
    String? account,
  }) async {
    final content = previewContent(preview: preview, sender: sender, message: message, test: test);
    final (title, body, name) = content;
    if (Platform.isAndroid) {
      final result = await _channel.invokeMapMethod<String, Object?>(
        test ? 'testBanner' : 'showMessage',
        {
          'cid': cid,
          'title': title,
          'body': body,
          if (sequence != null) 'seq': sequence,
          if (account != null) 'account': account,
          if (name.isNotEmpty) 'sender': name,
        },
      );
      return result ?? {'status': 'unavailable'};
    }
    if (Platform.isWindows) {
      final initialization = _windows ??= _initializeWindows();
      FlutterLocalNotificationsWindows? notifier;
      try {
        notifier = await initialization;
      } catch (_) {
        // A missing native library or failed registration can be retried.
      }
      if (notifier == null) {
        if (identical(_windows, initialization)) _windows = null;
        return {'status': 'desktop_unavailable'};
      }
      try {
        await notifier.show(id: _windowsNotificationId++, title: title, body: body);
        return {'status': 'posted'};
      } on Exception {
        return {'status': 'desktop_unavailable'};
      }
    }
    if (!Platform.isLinux) return {'status': 'unsupported'};

    const markup = HtmlEscape(HtmlEscapeMode.element);
    try {
      final process = await Process.start('notify-send', [
        '--app-name=Loom',
        '--icon=internet-chat',
        '--category=im.received',
        '--',
        title,
        markup.convert(body),
      ]);
      final stdout = process.stdout.drain<void>();
      final stderr = process.stderr.drain<void>();
      final code = await process.exitCode.timeout(const Duration(seconds: 4), onTimeout: () {
        process.kill();
        return -1;
      });
      await Future.wait([stdout, stderr]);
      return {'status': code == 0 ? 'posted' : 'desktop_unavailable', 'exitCode': code};
    } on ProcessException {
      return {'status': 'notify_send_missing'};
    }
  }

  static (String title, String body, String sender) previewContent({
    required NotificationPreview preview,
    required String sender,
    required String message,
    bool test = false,
  }) {
    final name = preview == NotificationPreview.notice ? '' : _shorten(sender, 80);
    final title = name.isEmpty ? 'Loom' : name;
    final text = preview == NotificationPreview.message ? _shorten(message, 180) : '';
    final generic = test ? '这是一条横幅测试通知' : '你有新消息';
    return (title, text.isEmpty ? generic : text, name);
  }

  static String _shorten(String value, int limit) =>
      String.fromCharCodes(value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim().runes.take(limit));
}
