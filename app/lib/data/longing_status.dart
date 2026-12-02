import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// An explicit, account-session connection to a Longing console.
class LongingStatus extends ChangeNotifier {
  static final _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      followRedirects: false,
    ),
  );
  ({Uri endpoint, String token})? _connection;
  String _task = '';
  String get task => _task;
  bool get connected => _connection != null;
  bool _active = true;

  static Uri endpointFor(String address) {
    final uri = Uri.tryParse(address.trim());
    final loopback =
        uri != null &&
        const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback))) {
      throw const FormatException('请输入 HTTPS 地址，本机连接可使用 HTTP');
    }
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.endsWith('/dsh-longing/api/life')) return uri.replace(path: path);
    if (path.endsWith('/dsh-longing')) {
      return uri.replace(path: '$path/api/life');
    }
    return uri.replace(path: '$path/dsh-longing/api/life');
  }

  Future<void> connect(String address, String token) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty || cleanToken.contains(RegExp(r'[\r\n]'))) {
      throw const FormatException('请输入 Longing 面板令牌');
    }
    final connection = (endpoint: endpointFor(address), token: cleanToken);
    final task = await _request(connection);
    if (!_active) return;
    _connection = connection;
    _task = task;
    notifyListeners();
  }

  Future<void> refresh() async {
    final connection = _connection;
    if (connection == null) return;
    final task = await _request(connection);
    if (!_active || _connection != connection) return;
    _task = task;
    notifyListeners();
  }

  Future<void> save(String task) async {
    final connection = _connection;
    if (connection == null) throw StateError('Longing 未连接');
    final saved = await _request(connection, task: task);
    if (!_active || _connection != connection) return;
    _task = saved;
    notifyListeners();
  }

  void disconnect() {
    _connection = null;
    _task = '';
    notifyListeners();
  }

  @override
  void dispose() {
    _active = false;
    _connection = null;
    super.dispose();
  }

  static Future<String> _request(
    ({Uri endpoint, String token}) connection, {
    String? task,
  }) async {
    final result = await _http.requestUri<Object?>(
      connection.endpoint,
      data: task == null ? null : {'action': 'task', 'task': task},
      options: Options(
        method: task == null ? 'GET' : 'POST',
        headers: {'x-desire-token': connection.token},
      ),
    );
    final data = result.data;
    if (data is! Map || data['task'] is! String) {
      throw const FormatException('Longing 响应缺少任务字段');
    }
    return data['task'] as String;
  }
}
