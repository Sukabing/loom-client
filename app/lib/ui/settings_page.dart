import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/config.dart';
import '../core/device.dart';
import '../core/diagnostics.dart';
import '../core/control_diagnostics.dart';
import '../core/message_notifications.dart';
import '../core/version.dart';
import '../data/media.dart';
import '../state/app_state.dart';
import 'avatar.dart';
import 'server_status_page.dart';

/// 设置页。
///
/// 三块：资料（头像 / 显示名 / 签名）、外观（深色模式）、账号（短码 / 设备 / 版本）。
///
/// 一条设计原则：**显示名和账号 ID 别混着讲**。
/// 账号 ID（custom_id）是别人找到你的主要方式；显示名可以随便改、可以重名。
/// 老账号还没领取 ID 时继续显示旧短码（alias），不假装它不存在。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _busy = false;
  bool _savingCloseBehavior = false;

  AppState get _app => context.read<AppState>();

  // ─── 头像 ──────────────────────────────────────────────

  Future<void> _pickAvatar() async {
    if (_busy) return;
    final source = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍一张'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            if ((_app.me?.avatar ?? '').isNotEmpty)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.red),
                title: const Text('移除头像', style: TextStyle(color: Colors.red)),
                onTap: () => Navigator.pop(ctx, 'remove'),
              ),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('取消'),
              onTap: () => Navigator.pop(ctx),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;

    if (source == 'remove') {
      await _save(avatar: '');
      return;
    }

    final file = source == 'camera' ? await Media.takePhoto(limit: 512) : await Media.pickImage(limit: 512);
    final path = file?.path;
    if (path == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final fid = await _app.uploadAvatar(path);
      if (!mounted) return;
      if (fid == null) {
        _toast('上传失败，检查网络或服务端');
        return;
      }
      await _save(avatar: fid);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ─── 文本字段 ──────────────────────────────────────────

  String _customIdSubtitle() {
    final id = _app.me?.customId ?? '';
    if (id.isEmpty) return '未设置，别人只能靠旧短码找你';
    final next = _app.me?.customIdNextChangeAt ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (next > now) {
      final days = ((next - now) / Duration.millisecondsPerDay).ceil();
      return '@$id · $days 天后可修改';
    }
    return '@$id';
  }

  Future<void> _editCustomId() async {
    final cur = _app.me?.customId ?? '';
    final next = await _promptText(
      title: '账号 ID',
      hint: '3~24 位字母、数字、下划线或连字符',
      initial: cur,
      maxLength: 24,
    );
    if (next == null) return;
    // 服务端本来就按小写存；这里先规范一次，避免"看起来一样却不一致"。
    final value = next.trim().toLowerCase();
    if (value == cur) return;
    final err = await _app.checkCustomId(value);
    if (err != null) {
      _toast(err);
      return;
    }
    await _save(customId: value);
  }

  Future<void> _editName() async {
    final cur = _app.me?.displayName ?? '';
    final next = await _promptText(
      title: '显示名',
      hint: '1~24 个字符，可以重名',
      initial: cur,
      maxLength: 24,
    );
    if (next == null || next == cur) return;
    if (next.isEmpty) {
      _toast('显示名不能为空');
      return;
    }
    await _save(displayName: next);
  }

  Future<void> _editBio() async {
    final cur = _app.me?.bio ?? '';
    final next = await _promptText(
      title: '个性签名',
      hint: '最多 80 个字符，留空表示不写',
      initial: cur,
      maxLength: 80,
      maxLines: 3,
    );
    if (next == null || next == cur) return;
    await _save(bio: next);
  }

  Future<String?> _promptText({
    required String title,
    required String hint,
    required String initial,
    required int maxLength,
    int maxLines = 1,
  }) {
    final ctrl = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLines: maxLines,
              maxLength: maxLength,
              decoration: InputDecoration(hintText: hint, border: const OutlineInputBorder()),
              onSubmitted: maxLines == 1 ? (v) => Navigator.pop(ctx, v.trim()) : null,
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  /// 公开开关。改完立刻生效 —— 不弹二次确认：
  /// 它随时可以再拨回来，问一句只是徒增操作。
  Future<void> _togglePublic(bool value) async {
    await _save(profilePublic: value);
    if (!mounted) return;
    _toast(value ? '资料已公开' : '资料已设为不公开');
  }

  Future<void> _save({
    String? customId,
    String? displayName,
    String? avatar,
    String? bio,
    bool? profilePublic,
  }) async {
    setState(() => _busy = true);
    try {
      final err = await _app.saveProfile(
        customId: customId,
        displayName: displayName,
        avatar: avatar,
        bio: bio,
        profilePublic: profilePublic,
      );
      if (!mounted) return;
      if (err != null) _toast(err);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _setCloseToTray(bool enabled) async {
    if (_savingCloseBehavior) return;
    setState(() => _savingCloseBehavior = true);
    try {
      if (!await _app.setCloseToTray(enabled) && mounted) {
        showFToast(context: context, title: const Text('未能保存窗口关闭设置'));
      }
    } finally {
      if (mounted) setState(() => _savingCloseBehavior = false);
    }
  }

  /// 一行说明"这台机器是从哪个地址、什么时候登上来的"。
  ///
  /// 数据来自 /api/bootstrap 的 login 字段 —— 服务端记的，不是本地猜的。
  String _loginLine(AppState app) {
    final l = app.loginInfo;
    if (l == null) return '还没拿到服务端记录';
    final ip = (l['ip'] as String?)?.isNotEmpty == true ? l['ip'] as String : '未知地址';
    final at = _fmtTime(l['login_at'] as int?);
    return at.isEmpty ? ip : '$ip · $at';
  }

  static String _fmtTime(int? ms) {
    if (ms == null || ms == 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  /// 登录历史：哪台设备、什么地址、什么时候、现在还是不是在线。
  ///
  /// 只说事实。谁能登录、谁能踢、谁能拉黑，那是服务端的事，不在这页瞎承诺。
  Future<void> _showLogins(BuildContext context) async {
    final app = context.read<AppState>();
    final r = await app.api.myLogins();
    if (!context.mounted) return;
    final rows = <Map<String, dynamic>>[];
    if (r.ok && r.data != null) {
      for (final j in (r.data!['logins'] as List?) ?? []) {
        if (j is Map) rows.add(j.cast<String, dynamic>());
      }
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('登录历史'),
        content: SizedBox(
          width: 380,
          child: rows.isEmpty
              ? const Text('没有记录')
              : ListView.separated(
                  shrinkWrap: true,
                  itemCount: rows.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final j = rows[i];
                    final state = j['state_text'] as String? ?? '';
                    final online = j['state'] == 1;
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        online ? Icons.smartphone : Icons.smartphone_outlined,
                        size: 20,
                        color: online ? const Color(0xFF15803D) : null,
                      ),
                      title: Text(
                        '${j['device_name'] ?? '未知设备'} · ${j['platform'] ?? ''}',
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        '${j['ip'] ?? ''} · ${_fmtTime(j['login_at'] as int?)} · $state',
                        style: const TextStyle(fontSize: 12),
                      ),
                    );
                  },
                ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
      ),
    );
  }

  // ─── 退出登录 ──────────────────────────────────────────

  Future<void> _logout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('本地缓存的消息会保留，重新登录后接着用。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('退出', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _app.logout();
    if (!mounted) return;
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  // ─── 渲染 ──────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final me = app.me;
    final colors = context.theme.colors;
    final style = context.theme.typography;

    Widget sectionLabel(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
          child: Text(text, style: style.sm.copyWith(color: colors.mutedForeground)),
        );

    return FScaffold(
      header: FHeader.nested(
        prefixes: [
          FButton.icon(
            onPress: () => Navigator.of(context).pop(),
            child: const Icon(Icons.arrow_back_rounded),
          ),
        ],
        title: const Text('设置'),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          // ── 资料卡 ──
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                GestureDetector(
                  onTap: _busy ? null : _pickAvatar,
                  child: Stack(
                    children: [
                      UserAvatar(
                        size: 68,
                        fileId: me?.avatar ?? '',
                        name: me?.displayName ?? '?',
                      ),
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: colors.background,
                            shape: BoxShape.circle,
                            border: Border.all(color: colors.border),
                          ),
                          child: Icon(Icons.photo_camera_outlined,
                              size: 13, color: colors.mutedForeground),
                        ),
                      ),
                      if (_busy)
                        Positioned.fill(
                          child: Container(
                            decoration: const BoxDecoration(
                                color: Colors.black38, shape: BoxShape.circle),
                            child: const Center(
                              child: SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(me?.displayName ?? '…',
                          style: style.lg.copyWith(fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 3),
                      GestureDetector(
                        onTap: (me?.customId ?? '').isEmpty
                            ? null
                            : () async {
                                final accountId = me!.customId;
                                await Clipboard.setData(ClipboardData(text: accountId));
                                _toast('账号 ID $accountId 已复制');
                              },
                        child: Row(
                          children: [
                            Text(
                                (me?.customId ?? '').isNotEmpty
                                    ? '@${me!.customId}'
                                    : '未设置账号 ID',
                                style: style.xs.copyWith(color: colors.mutedForeground)),
                            const SizedBox(width: 4),
                            Icon(Icons.copy_rounded, size: 11, color: colors.mutedForeground),
                          ],
                        ),
                      ),
                      if ((me?.bio ?? '').isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(me!.bio,
                            style: style.xs.copyWith(color: colors.mutedForeground),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),

          sectionLabel('资料'),
          FTileGroup(
            children: [
              FTile(
                prefix: const Icon(Icons.alternate_email, size: 20),
                title: const Text('账号 ID'),
                subtitle: Text(_customIdSubtitle(),
                    style: style.xs.copyWith(color: colors.mutedForeground)),
                suffix: const Icon(Icons.chevron_right, size: 18),
                onPress: _busy ? null : _editCustomId,
              ),
              FTile(
                prefix: const Icon(Icons.badge_outlined, size: 20),
                title: const Text('显示名'),
                subtitle: Text(me?.displayName ?? '-',
                    style: style.xs.copyWith(color: colors.mutedForeground)),
                suffix: const Icon(Icons.chevron_right, size: 18),
                onPress: _editName,
              ),
              FTile(
                prefix: const Icon(Icons.format_quote_outlined, size: 20),
                title: const Text('个性签名'),
                subtitle: Text(
                  (me?.bio ?? '').isEmpty ? '还没写' : me!.bio,
                  style: style.xs.copyWith(color: colors.mutedForeground),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                suffix: const Icon(Icons.chevron_right, size: 18),
                onPress: _editBio,
              ),
              FTile(
                prefix: const Icon(Icons.account_circle_outlined, size: 20),
                title: const Text('换头像'),
                subtitle: Text((me?.avatar ?? '').isEmpty ? '用显示名首字代替' : '已设置',
                    style: style.xs.copyWith(color: colors.mutedForeground)),
                suffix: const Icon(Icons.chevron_right, size: 18),
                onPress: _busy ? null : _pickAvatar,
              ),
              FTile(
                prefix: Icon(
                  (me?.profilePublic ?? true)
                      ? Icons.public_rounded
                      : Icons.visibility_off_outlined,
                  size: 20,
                ),
                title: const Text('公开我的资料'),
                subtitle: Text(
                  (me?.profilePublic ?? true)
                      ? '好友和非好友都能看到头像、昵称、签名'
                      : '别人只看得到你的账号 ID，看不到头像和签名',
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
                suffix: FSwitch(
                  value: me?.profilePublic ?? true,
                  onChange: _busy ? null : _togglePublic,
                ),
              ),
            ],
          ),

          if (Platform.isAndroid)
            FTile(
              prefix: const Icon(Icons.notifications_outlined),
              title: const Text('Android 消息横幅'),
              subtitle: const Text('授权通知并开启横幅。正在查看当前会话时不会重复提醒。'),
              onPress: () async {
                try {
                  await const MethodChannel('loom/notifications').invokeMethod<void>('openSettings');
                } on PlatformException {
                  if (context.mounted) showFToast(context: context, title: const Text('请从系统设置打开 Loom 通知权限'));
                } on MissingPluginException {
                  if (context.mounted) showFToast(context: context, title: const Text('请从系统设置打开 Loom 通知权限'));
                }
              },
            ),
          if (Platform.isAndroid)
            FTile(
              prefix: const Icon(Icons.sync),
              title: const Text('关闭界面后继续接收'),
              subtitle: Text(
                '通过自建服务器接收，点常驻通知可返回 Loom。\n${app.backgroundReceiverStatus}',
              ),
              suffix: FSwitch(
                value: app.backgroundReceiverEnabled,
                onChange: app.setBackgroundReceiverEnabled,
              ),
            ),
          if (Platform.isAndroid && !app.backgroundReceiverEnabled)
            FTile(
              prefix: const Icon(Icons.cloud_done_outlined),
              title: const Text('Android 系统推送'),
              subtitle: Text(app.systemPushStatus),
              suffix: FSwitch(value: app.systemPushEnabled, onChange: app.setSystemPushEnabled),
            ),
          if (MessageNotifications.isSupported)
            FTile(
              prefix: const Icon(Icons.visibility_outlined),
              title: const Text('通知预览'),
              subtitle: const Text('选择系统通知显示的内容。'),
              // FScaffold 不像 Scaffold 那样自带 Material 祖先，而
              // DropdownButton 是 Material 组件：缺了它 release 下会画成
              // 灰块、debug 下整页 build 失败。单独给它包一层，别为此把
              // 整页内容缩进改一遍。
              suffix: Material(
                type: MaterialType.transparency,
                child: DropdownButton<NotificationPreview>(
                  value: app.notificationPreview,
                  items: const [
                    DropdownMenuItem(value: NotificationPreview.notice, child: Text('仅提示')),
                    DropdownMenuItem(value: NotificationPreview.sender, child: Text('仅显示发信者')),
                    DropdownMenuItem(value: NotificationPreview.message, child: Text('发信者和正文')),
                  ],
                  onChanged: (mode) {
                    if (mode != null) app.setNotificationPreview(mode);
                  },
                ),
              ),
            ),
          if (MessageNotifications.isSupported)
            Builder(builder: (context) {
              final (title, body, _) = MessageNotifications.previewContent(
                preview: app.notificationPreview,
                sender: 'Loom 测试发信者',
                message: '这是一条消息预览',
              );
              return FTile(
                prefix: const Icon(Icons.preview_outlined),
                title: Text(title),
                subtitle: Text(body),
              );
            }),
          if (MessageNotifications.isSupported)
            FTile(
              prefix: const Icon(Icons.notifications_active_outlined),
              title: const Text('发送测试横幅'),
              subtitle: const Text('在本机测试系统通知，无需连接服务器。'),
              onPress: () async {
                String? message;
                try {
                  final result = await app.testMessageNotification();
                  Diagnostics.add('notification.test', result);
                  message = switch (result['status']) {
                    'permission_denied' || 'app_disabled' => '请先允许 Loom 的通知权限',
                    'notify_send_missing' => '请安装桌面通知工具 notify-send',
                    'desktop_unavailable' => '无法连接桌面通知服务',
                    'channel_disabled' => '请在系统设置中开启消息频道',
                    'posted' when (result['importance'] is int && (result['importance'] as int) < 4) ||
                        result['soundConfigured'] == false => '通知已提交，请在系统频道设置中开启横幅和声音',
                    'posted' when result['interruptionFilter'] == 2 ||
                        result['interruptionFilter'] == 3 ||
                        result['interruptionFilter'] == 4 => '通知已提交，系统勿扰模式可能抑制横幅',
                    'posted' => null,
                    _ => '无法提交测试通知',
                  };
                } on PlatformException {
                  message = '无法提交测试通知';
                } on MissingPluginException {
                  message = '请安装包含新版 Android 通知代码的 APK';
                }
                if (message != null && context.mounted) {
                  showFToast(context: context, title: Text(message));
                }
              },
            ),
          FTile(
            prefix: const Icon(Icons.file_download_outlined),
            title: const Text('导出调试日志'),
            subtitle: const Text('导出本次运行的连接事件、控件结构和操作记录，最多 10 MB。'),
            onPress: () async {
              try {
                ControlDiagnostics.captureCurrent?.call();
                final text = 'Loom $appVersion\n${Diagnostics.export()}\n';
                final bytes = Uint8List.fromList(utf8.encode(text));
                final bool saved;
                if (Platform.isAndroid) {
                  saved = await const MethodChannel('loom/notifications')
                      .invokeMethod<bool>('exportDiagnostics', {'text': text}) == true;
                } else {
                  final path = await FilePicker.platform.saveFile(
                    fileName: 'loom-diagnostics.txt',
                    bytes: bytes,
                  );
                  if (path != null && (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
                    await File(path).writeAsBytes(bytes);
                  }
                  saved = path != null;
                }
                if (saved && context.mounted) {
                  showFToast(context: context, title: const Text('已保存调试日志'));
                }
              } catch (_) {
                if (context.mounted) {
                  showFToast(context: context, title: const Text('日志导出失败'));
                }
              }
            },
          ),
          sectionLabel('聊天'),
          FTileGroup(
            children: [
              FTile(
                prefix: const Icon(Icons.keyboard_return, size: 20),
                title: const Text('回车发送消息'),
                subtitle: Text(
                  app.enterToSend
                      ? 'Enter 发送，Shift+Enter 换行；输入法选词时不会误发'
                      : '默认关闭：Enter 换行。开启后用 Enter 发送',
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
                suffix: FSwitch(
                  value: app.enterToSend,
                  onChange: app.setEnterToSend,
                ),
              ),
            ],
          ),

          if (AppState.supportsCloseToTray) ...[
            sectionLabel('窗口'),
            FTile(
              prefix: const Icon(Icons.move_to_inbox_outlined),
              title: const Text('关闭窗口时隐藏到系统托盘'),
              subtitle: const Text('通过托盘菜单打开或退出 Loom。'),
              suffix: FSwitch(
                value: app.closeToTray,
                onChange: _savingCloseBehavior ? null : _setCloseToTray,
              ),
            ),
          ],

          sectionLabel('外观'),
          FTileGroup(
            children: [
              for (final opt in const [
                (ThemeMode.system, '跟随系统', Icons.brightness_auto_outlined),
                (ThemeMode.light, '浅色', Icons.light_mode_outlined),
                (ThemeMode.dark, '深色', Icons.dark_mode_outlined),
              ])
                FTile(
                  prefix: Icon(opt.$3, size: 20),
                  title: Text(opt.$2),
                  suffix: app.themeMode == opt.$1
                      ? Icon(Icons.check_rounded, size: 18, color: colors.primary)
                      : null,
                  onPress: () { app.setThemeMode(opt.$1); },
                ),
            ],
          ),

          sectionLabel('账号'),
          FTileGroup(
            children: [
              FTile(
                prefix: const Icon(Icons.tag, size: 20),
                title: const Text('UID'),
                subtitle: Text('${me?.uid ?? '-'}',
                    style: style.xs.copyWith(color: colors.mutedForeground)),
              ),
              FTile(
                prefix: const Icon(Icons.phonelink_lock_outlined, size: 20),
                title: const Text('本机设备'),
                subtitle: Text(
                  '${(me?.deviceName ?? '').isEmpty ? '未知设备' : me!.deviceName}'
                  '${app.device == null ? '' : ' · ${app.device!.classLabel}'}'
                  '${(app.device?.deviceId ?? '').isEmpty ? '' : ' · ${app.device!.deviceId}'}',
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
              ),
              FTile(
                prefix: const Icon(Icons.login_rounded, size: 20),
                title: const Text('登录位置'),
                subtitle: Text(
                  _loginLine(app),
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
                onPress: () => _showLogins(context),
              ),
              FTile(
                prefix: Icon(
                  app.conn == ConnState.online ? Icons.cloud_done_outlined : Icons.cloud_off_outlined,
                  size: 20,
                ),
                title: const Text('服务端'),
                subtitle: Text(
                  '${Config.httpBase}'
                  '${app.serverVersion == null ? '' : ' · v${app.serverVersion} ${app.serverMilestone ?? ''}'}',
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
              ),
              // 只读页：普通客户端能看资源占用，管理员专属字段由服务端决定。
              FTile(
                prefix: const Icon(Icons.monitor_heart_outlined, size: 20),
                title: const Text('服务器状态'),
                subtitle: Text(
                  '文件 / 消息 / CPU 内存 / 网络，只读',
                  style: style.xs.copyWith(color: colors.mutedForeground),
                ),
                suffix: const Icon(Icons.chevron_right, size: 18),
                onPress: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const ServerStatusPage()),
                ),
              ),
            ],
          ),

          sectionLabel('关于'),
          FTileGroup(
            children: [
              FTile(
                prefix: const Icon(Icons.layers_outlined, size: 20),
                title: const Text('登录格子'),
                subtitle: Text(DeviceIdentity.classRule,
                    style: style.xs.copyWith(color: colors.mutedForeground)),
              ),
              FTile(
                prefix: const Icon(Icons.info_outline, size: 20),
                title: const Text('版本'),
                subtitle: Text(versionLabel,
                    style: style.xs.copyWith(color: colors.mutedForeground)),
              ),
            ],
          ),

          const SizedBox(height: 24),
          FButton(
            onPress: _logout,
            prefix: const Icon(Icons.logout, size: 18),
            child: const Text('退出登录'),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text(
              '账号 ID 是别人找你的地址，显示名可以随时改；30 天内只能改一次 ID。',
              textAlign: TextAlign.center,
              style: style.xs.copyWith(color: colors.mutedForeground),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
