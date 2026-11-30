import 'package:shared_preferences/shared_preferences.dart';

/// 一个解析完成的服务器地址。
///
/// 「协议 → 是否 TLS」和「默认端口」只允许在这里决定，别在别的地方再抠字符串：
/// 之前 ws / http / 设置页各自拼 `$proto://$host`，一旦 host 里混进协议头
/// 就会拼出 `https://http://...` 这种地址。
class ServerEndpoint {
  /// 不带方括号、不带端口：`127.0.0.1` / `lobby.example.com` / `::1`
  final String hostname;

  /// 1..65535
  final int port;

  /// true = https / wss，false = http / ws
  final bool tls;

  const ServerEndpoint({
    required this.hostname,
    required this.port,
    required this.tls,
  });

  bool get isIpv6 => hostname.contains(':');

  /// 写回配置、显示、和用户输入比较用的规范形式：`host:port`，IPv6 带方括号
  String get host => isIpv6 ? '[$hostname]:$port' : '$hostname:$port';

  String get httpBase => '${tls ? 'https' : 'http'}://$host';

  String get wsBase => '${tls ? 'wss' : 'ws'}://$host';

  @override
  String toString() => '${tls ? 'tls' : 'plain'} $host';
}

/// 服务器地址在**运行时可改**，不再是编译期常量。
///
/// 这样同一个 APK 装到任何手机上，用户只要填自己的服务器地址 + 密钥就能用，
/// 不需要为了换 IP 重新打包。
///
/// 默认值（首次启动时预填）可以在打包时注入：
///   flutter build apk --release --dart-define=API_HOST=lobby.example.com
///   flutter build apk --debug  --dart-define=API_HOST=http://192.168.1.10:18080
class Config {
  /// 默认地址。注意**默认值里显式带 `http://`**：
  ///
  /// 规则是「只有显式写明 http 才允许明文」，如果这里裸写 `127.0.0.1:18080`，
  /// 默认开关又要求开 TLS，首次启动就会拿 https 去打一台本地明文服务。
  /// 所以默认值自己把"我要明文"说清楚；线上部署请用不带协议的形式
  /// （`API_HOST=lobby.example.com` → 默认 https:443）。
  static const String _defaultHost = String.fromEnvironment(
    'API_HOST',
    defaultValue: 'http://127.0.0.1:18080',
  );

  /// 默认开 TLS。只有地址里**显式**写了 `http://` / `ws://` 才走明文。
  /// 老部署 / 临时联调可以用 `--dart-define=USE_TLS=false` 全局退回明文。
  static const bool _defaultTls = bool.fromEnvironment('USE_TLS', defaultValue: true);

  /// 明文默认端口。服务端（Loom）默认就开在 18080。
  static const int defaultPort = 18080;

  /// TLS 默认端口。没写端口又走 TLS 时补这个，避免用户输入域名去连 18080。
  static const int defaultTlsPort = 443;

  static ServerEndpoint _endpoint =
      parse(_defaultHost, fallbackTls: _defaultTls) ??
          const ServerEndpoint(hostname: '127.0.0.1', port: defaultPort, tls: false);

  /// 规范形式 `host:port`（IPv6 带方括号）。老调用点拿它填输入框 / 做比较。
  static String get host => _endpoint.host;

  static bool get tls => _endpoint.tls;

  /// 当前生效的完整地址（含端口），需要 hostname / port 分开看时用 [endpoint]。
  static ServerEndpoint get endpoint => _endpoint;

  static String get httpBase => _endpoint.httpBase;

  static String get wsBase => _endpoint.wsBase;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    // 老版本只存了裸 host + 一个布尔 tls，继续认：
    //   - 地址里显式写了协议，协议说了算（新版本写盘就是这个形式）
    //   - 没写协议，才用存下来的布尔值兜底
    final saved = prefs.getString('server_host');
    final savedTls = prefs.getBool('server_tls');
    _endpoint = (saved == null ? null : parse(saved, fallbackTls: savedTls ?? _defaultTls)) ??
        parse(_defaultHost, fallbackTls: _defaultTls) ??
        const ServerEndpoint(hostname: '127.0.0.1', port: defaultPort, tls: false);
  }

  /// 解析用户输入的服务器地址。
  ///
  /// 统一交给 `Uri` 的 authority 解析器，不再自己写正则 —— 旧正则版本有三个坑：
  ///   - `::1` / `[::1]` 被当成「主机:端口」，IPv6 直接废掉
  ///   - `host:99999` 这种越界端口被当成合法
  ///   - 只剥离 http(s)，`wss://` 会被当成主机名的一部分
  ///
  /// 规则：
  ///   - 允许的协议只有 http / https / ws / wss；其它协议（ftp 等）判非法
  ///   - https / wss → TLS；http / ws → 明文
  ///   - 没写协议：用 [fallbackTls]（缺省按默认开关，即走 TLS）
  ///   - 端口必须落在 1..65535；没写端口时 TLS 补 443，明文补 [defaultPort]
  ///   - 路径 / query / fragment 一律丢弃（只保留 origin）
  ///
  /// 解析失败返回 null。调用方据此判断「地址不合法」，不要自己再猜一遍。
  static ServerEndpoint? parse(String raw, {bool? fallbackTls}) {
    var tls = fallbackTls ?? _defaultTls;
    var s = raw.trim();
    if (s.isEmpty) return null;

    // 1. 协议头
    final scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://').firstMatch(s);
    if (scheme != null) {
      final name = scheme.group(1)!.toLowerCase();
      if (name != 'http' && name != 'https' && name != 'ws' && name != 'wss') return null;
      tls = name == 'https' || name == 'wss';
      s = s.substring(scheme.end);
    } else if (s.contains('://')) {
      // `ftp:/x`、`://host` 这类残缺写法：不猜，直接非法
      return null;
    }

    // 2. 去掉尾部斜杠，剩下的交给 Uri 当 authority 解析
    s = s.replaceFirst(RegExp(r'/+$'), '');
    if (s.isEmpty) return null;

    final Uri uri;
    try {
      uri = Uri.parse('//$s');
    } on FormatException {
      return null;
    }

    // 地址栏里放 user@pass@ 没意义，当成格式错误
    if (uri.userInfo.isNotEmpty) return null;

    final hostname = uri.host;
    if (hostname.isEmpty) return null;

    // Uri 不校验主机名合法性（"a b" 也能解析出 host），这里补一刀。
    // IPv6 字面量必须带方括号，解析出来 host 里就会含冒号，单独放行。
    if (!hostname.contains(':')) {
      final hostOk = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$').hasMatch(hostname);
      if (!hostOk) return null;
    }

    // 3. 端口：Uri 对 >65535 不报错（`host:70000` 能解析出来），要自己卡。
    // 另外 `host:0` 在 Uri 里 hasPort == false，等同"没写端口"。
    final port = uri.hasPort ? uri.port : (tls ? defaultTlsPort : defaultPort);
    if (port < 1 || port > 65535) return null;

    return ServerEndpoint(hostname: hostname, port: port, tls: tls);
  }

  /// 规范化用户输入：返回 `host:port`（IPv6 带方括号），解析不了返回空串。
  /// 保留旧签名以兼容登录页的比较逻辑。
  static String normalizeHost(String raw, {bool? tls}) =>
      parse(raw, fallbackTls: tls)?.host ?? '';

  static Future<void> save(String host, {bool? tls}) async {
    // 显式协议优先于 tls 参数；没写协议才用传入值 / 当前值兜底
    final ep = parse(host, fallbackTls: tls ?? _endpoint.tls);
    // 解析不了就原地不动 —— 宁可继续用旧地址，也不要写进一个空 host
    if (ep == null) return;
    _endpoint = ep;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('server_host', ep.host);
    await prefs.setBool('server_tls', ep.tls);
  }

  static bool looksValid(String raw, {bool? tls}) => parse(raw, fallbackTls: tls) != null;
}
