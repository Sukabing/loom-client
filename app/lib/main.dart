import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'core/version.dart';
import 'core/control_diagnostics.dart';
import 'core/linux_debug.dart';
import 'data/models.dart';
import 'state/app_state.dart';
import 'ui/home_page.dart';
import 'ui/chat_page.dart';
import 'ui/login_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 桌面平台 sqflite 需要 ffi 初始化；移动端不用
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    sqfliteFfiInit();
    // Linux release builds have stalled waiting for the FFI worker to return
    // simple cache queries. Use the in-process factory for this local cache.
    databaseFactory = Platform.isLinux ? databaseFactoryFfiNoIsolate : databaseFactoryFfi;
  }

  final app = AppState();
  await app.boot();

  runApp(
    ChangeNotifierProvider.value(
      value: app,
      child: const LoomApp(),
    ),
  );
}

class LoomApp extends StatefulWidget {
  const LoomApp({super.key});

  @override
  State<LoomApp> createState() => _LoomAppState();
}

class _LoomAppState extends State<LoomApp> {
  late final AppLifecycleListener _lifecycle;
  late final LinuxDebug _debug;
  final _navigator = GlobalKey<NavigatorState>();
  static const _notifications = MethodChannel('loom/notifications');

  Future<void> _openNotification(Map<Object?, Object?>? target) async {
    if (!mounted || target == null) return;
    final app = context.read<AppState>();
    final cid = target['cid'];
    final account = target['account'];
    if (cid is! String || account is! String ||
        account != app.notificationAccount || !app.loggedIn) {
      return;
    }
    Conversation? findConversation() {
      for (final conversation in app.conversations) {
        if (conversation.id == cid) return conversation;
      }
      return null;
    }

    var conversation = findConversation();
    if (conversation == null) {
      await app.refreshConversations();
      conversation = findConversation();
    }
    final navigator = _navigator.currentState;
    if (!mounted || navigator == null || conversation == null ||
        account != app.notificationAccount || !app.loggedIn) {
      return;
    }
    final destination = conversation;
    navigator.popUntil((route) => route.isFirst);
    unawaited(navigator.push<void>(MaterialPageRoute(
      builder: (_) => ChatPage(conversation: destination),
    )));
  }

  Future<void> _readNotificationLaunch() async {
    try {
      await _openNotification(await _notifications.invokeMapMethod<Object?, Object?>('takeOpenedMessage'));
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  @override
  void initState() {
    super.initState();
    final app = context.read<AppState>();
    _debug = LinuxDebug(app, (cid) {
      final navigator = _navigator.currentState;
      if (navigator == null) return false;
      final conversation = app.conversations.firstWhere((item) => item.id == cid);
      navigator.popUntil((route) => route.isFirst);
      unawaited(navigator.push<void>(
        MaterialPageRoute(builder: (_) => ChatPage(conversation: conversation)),
      ));
      return true;
    })..start();
    if (Platform.isAndroid) {
      _notifications.setMethodCallHandler((call) async {
        if (call.method == 'messageOpened') await _readNotificationLaunch();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_readNotificationLaunch());
      });
    }
    _lifecycle = AppLifecycleListener(onResume: () {
      if (mounted) unawaited(context.read<AppState>().refreshAfterResume());
    });
  }

  @override
  void dispose() {
    if (Platform.isAndroid) _notifications.setMethodCallHandler(null);
    _debug.stop();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();

    // FTheme 必须包在 MaterialApp 外面（用 builder），
    // 这样 Navigator push 出去的页面也在这个主题里。
    //
    // 深色模式要同时改两层：Material 的 brightness（影响对话框、TextField）
    // 和 forui 的 FThemeData（影响 FTile / FButton / FScaffold）。
    // 只改一层会出现"卡片是深的、弹窗是白的"。
    Widget themed(BuildContext ctx, Widget? child) {
      final dark = Theme.of(ctx).brightness == Brightness.dark;
      return FTheme(
        data: dark ? FThemes.zinc.dark : FThemes.zinc.light,
        child: FToaster(child: ControlDiagnostics(child: child ?? const SizedBox.shrink())),
      );
    }

    return MaterialApp(
      navigatorKey: _navigator,
      title: 'Loom $appMilestone',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: 'Noto Sans SC',
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        fontFamily: 'Noto Sans SC',
        brightness: Brightness.dark,
      ),
      themeMode: app.themeMode,
      builder: themed,
      home: const _Gate(),
    );
  }
}

/// 启动门：booting 时显示加载，登录了就进主页
class _Gate extends StatelessWidget {
  const _Gate();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();

    if (app.booting) {
      return FScaffold(
        child: const Center(child: CircularProgressIndicator()),
      );
    }

    return app.loggedIn ? const HomePage() : const LoginPage();
  }
}
