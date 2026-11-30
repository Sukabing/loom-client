import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:provider/provider.dart';

import '../core/config.dart';
import '../core/version.dart';
import '../state/app_state.dart';

/// 登录页 —— 用户只需要两样东西：服务器地址（默认已填好）和密钥。
///
/// 设备码不用管：服务端在第一次成功登录时分配一个，客户端保存下来。
/// 同一台手机卸载重装也不会被锁（靠硬件指纹认人）。
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _keyCtrl = TextEditingController();
  final _idCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _serverCtrl = TextEditingController();
  bool _busy = false;
  bool _showServer = false;
  bool _usePassword = false; // false = 密钥登录，true = 账号 ID + 密码
  String? _error;
  bool _networkError = false;

  @override
  void initState() {
    super.initState();
    _serverCtrl.text = Config.host;
  }

  @override
  void dispose() {
    _keyCtrl.dispose();
    _idCtrl.dispose();
    _passwordCtrl.dispose();
    _serverCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    // 所有 context 依赖都必须在第一个 await 之前取出来
    final app = context.read<AppState>();

    final key = _keyCtrl.text.trim();
    final id = _idCtrl.text.trim();
    final password = _passwordCtrl.text;
    if (_usePassword) {
      if (id.isEmpty || password.isEmpty) {
        setState(() => _error = '请输入账号 ID 和密码');
        return;
      }
    } else if (key.isEmpty) {
      setState(() => _error = '请输入密钥');
      return;
    }

    final serverInput = _serverCtrl.text.trim();
    if (serverInput.isNotEmpty && Config.normalizeHost(serverInput) != Config.host) {
      if (!Config.looksValid(serverInput)) {
        setState(() => _error = '服务器地址格式不对，应该像 192.168.1.10:18080');
        return;
      }
      await Config.save(serverInput);
      if (!mounted) return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _networkError = false;
    });

    final ok = _usePassword
        ? await app.login('', customId: id, password: password)
        : await app.login(key);
    if (!mounted) return;

    setState(() {
      _busy = false;
      if (!ok) {
        _error = app.loginError ?? '登录失败';
        // 网络类错误单独标出来，措辞要让用户知道不是密钥的问题
        _networkError = _error != null &&
            (_error!.contains('无法连接') ||
                _error!.contains('服务器') ||
                _error!.contains('超时'));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final device = app.device;
    final colors = context.theme.colors;

    return FScaffold(
      childPad: true,
      child: Center(
        child: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 24),
                Icon(Icons.chat_bubble_outline_rounded, size: 56, color: colors.primary),
                const SizedBox(height: 16),
                Text('Loom',
                    textAlign: TextAlign.center, style: context.theme.typography.xl2),
                const SizedBox(height: 8),
                Text(
                  versionLabel,
                  textAlign: TextAlign.center,
                  style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
                ),
                const SizedBox(height: 6),
                Text(
                  _usePassword ? '用账号 ID 和密码登录' : '输入管理员给的密钥就能用',
                  textAlign: TextAlign.center,
                  style: context.theme.typography.sm.copyWith(color: colors.mutedForeground),
                ),
                const SizedBox(height: 20),

                // 登录方式切换：密钥 / 账号 ID + 密码
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('访问密钥')),
                    ButtonSegment(value: true, label: Text('账号 ID + 密码')),
                  ],
                  selected: {_usePassword},
                  onSelectionChanged: (v) =>
                      setState(() => _usePassword = v.first),
                  showSelectedIcon: false,
                ),
                const SizedBox(height: 20),

                // 被踢下线 / 密钥被收回时，这里说明一句为什么回到登录页
                if (app.kickNotice != null) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.logout_rounded, size: 16, color: Color(0xFF1D4ED8)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${app.kickNotice}（这把密钥同时只保持一个登录）',
                            style: const TextStyle(fontSize: 13, color: Color(0xFF1E3A8A)),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                ],

                if (_usePassword) ...[
                  FTextField(
                    controller: _idCtrl,
                    label: const Text('账号 ID'),
                    hint: 'example_user',
                    description: const Text('管理员分配的账号 ID'),
                    textInputAction: TextInputAction.next,
                    autofocus: true,
                  ),
                  const SizedBox(height: 14),
                  FTextField(
                    controller: _passwordCtrl,
                    label: const Text('密码'),
                    hint: '••••••••',
                    obscureText: true,
                    textInputAction: TextInputAction.done,
                  ),
                ] else
                  FTextField(
                    controller: _keyCtrl,
                    label: const Text('访问密钥'),
                    hint: 'LOOM-XXXX-XXXX-XXXX-XXXX',
                    description: const Text('大小写和连字符都不敏感'),
                    textInputAction: TextInputAction.done,
                    autofocus: true,
                  ),
                const SizedBox(height: 20),

                FButton(
                  onPress: _busy ? null : () { _submit(); },
                  prefix: _busy
                      ? const SizedBox(
                          width: 16, height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : null,
                  child: Text(_busy ? '正在验证…' : '登录'),
                ),

                if (_error != null) ...[
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _networkError ? const Color(0xFFFFFBEB) : const Color(0xFFFEF2F2),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                          color: _networkError ? const Color(0xFFFDE68A) : const Color(0xFFFECACA)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          _networkError ? Icons.cloud_off_rounded : Icons.error_outline,
                          size: 16,
                          color: _networkError ? const Color(0xFFB45309) : const Color(0xFFB91C1C),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _error!,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: _networkError
                                      ? const Color(0xFF92400E)
                                      : const Color(0xFF991B1B),
                                ),
                              ),
                              if (_networkError) ...[
                                const SizedBox(height: 6),
                                GestureDetector(
                                  onTap: () => setState(() => _showServer = true),
                                  child: const Text(
                                    '服务器没连上。点这里检查地址 →',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFFB45309),
                                      decoration: TextDecoration.underline,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: 24),

                // 服务器地址：默认收起，出问题时才需要动
                GestureDetector(
                  onTap: () => setState(() => _showServer = !_showServer),
                  child: Row(
                    children: [
                      Icon(Icons.dns_outlined, size: 14, color: colors.mutedForeground),
                      const SizedBox(width: 6),
                      Text(
                        '服务器 ${Config.host}',
                        style: context.theme.typography.xs
                            .copyWith(color: colors.mutedForeground),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        _showServer ? Icons.expand_less : Icons.expand_more,
                        size: 14,
                        color: colors.mutedForeground,
                      ),
                    ],
                  ),
                ),
                if (_showServer) ...[
                  const SizedBox(height: 10),
                  FTextField(
                    controller: _serverCtrl,
                    label: const Text('服务器地址'),
                    hint: '192.168.1.10:18080',
                    description: const Text('手机和电脑要在同一个 WiFi 下'),
                    keyboardType: TextInputType.url,
                  ),
                ],

                const SizedBox(height: 28),
                FDivider(),
                const SizedBox(height: 14),

                Row(
                  children: [
                    Icon(Icons.fingerprint, size: 14, color: colors.mutedForeground),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        device == null
                            ? '正在识别设备…'
                            : (device.deviceId.isEmpty
                                ? '设备待激活 · ${device.platform}'
                                : '已绑定 ${device.deviceId}'),
                        style: context.theme.typography.xs
                            .copyWith(color: colors.mutedForeground),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Text(
                  '一个密钥只能激活一台设备。\n同一台手机卸载重装会自动恢复，不用找人解绑。',
                  textAlign: TextAlign.center,
                  style: context.theme.typography.xs.copyWith(color: colors.mutedForeground),
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
