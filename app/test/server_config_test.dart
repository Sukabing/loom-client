import 'package:flutter_test/flutter_test.dart';

import 'package:loom/core/config.dart';

/// 服务器地址解析的回归测试。
///
/// 这一块以前用手写正则：`[::1]` 被当成"主机:端口"、`host:99999` 这种
/// 越界端口能过校验、`wss://` 被当成主机名的一部分、默认还关着 TLS。
/// 现在统一交给 Uri，这里把那些坑逐个钉住。
///
/// 只测纯解析（不碰 SharedPreferences），所以不需要 mock 插件。
void main() {
  group('显式协议：协议决定明文 / TLS', () {
    test('http → 明文，端口和 ws 地址都跟着走', () {
      final ep = Config.parse('http://192.168.1.10:18080')!;
      expect(ep.hostname, '192.168.1.10');
      expect(ep.port, 18080);
      expect(ep.tls, isFalse);
      expect(ep.host, '192.168.1.10:18080');
      expect(ep.httpBase, 'http://192.168.1.10:18080');
      expect(ep.wsBase, 'ws://192.168.1.10:18080');
    });

    test('https 不写端口 → 443，ws 变 wss', () {
      final ep = Config.parse('https://lobby.example.com')!;
      expect(ep.hostname, 'lobby.example.com');
      expect(ep.port, 443);
      expect(ep.tls, isTrue);
      expect(ep.httpBase, 'https://lobby.example.com:443');
      expect(ep.wsBase, 'wss://lobby.example.com:443');
    });

    test('ws / wss：长连接地址也能直接填', () {
      final plain = Config.parse('ws://chat.example.com:8080/ws')!;
      expect(plain.tls, isFalse);
      expect(plain.port, 8080);

      final secure = Config.parse('wss://chat.example.com')!;
      expect(secure.tls, isTrue);
      expect(secure.port, 443);
    });

    test('路径 / query 一律丢弃，只留 origin', () {
      final ep = Config.parse('https://example.com:9443/api/v1/ws?x=1#f')!;
      expect(ep.host, 'example.com:9443');
      expect(ep.httpBase, 'https://example.com:9443');
    });
  });

  group('不写协议：默认走 TLS', () {
    test('默认开关下裸主机 = https:443', () {
      final ep = Config.parse('lobby.example.com')!;
      expect(ep.tls, isTrue);
      expect(ep.port, Config.defaultTlsPort);
      expect(ep.httpBase, 'https://lobby.example.com:443');
    });

    test('显式传 fallbackTls:false 才允许裸主机走明文 + 18080', () {
      final ep = Config.parse('192.168.1.10', fallbackTls: false)!;
      expect(ep.tls, isFalse);
      expect(ep.port, Config.defaultPort);
      expect(ep.httpBase, 'http://192.168.1.10:18080');
    });

    test('地址自带的端口不会被默认端口覆盖', () {
      expect(Config.parse('host:8080', fallbackTls: true)!.port, 8080);
      expect(Config.parse('host:8080', fallbackTls: false)!.port, 8080);
    });
  });

  group('IPv6 字面量', () {
    test('[::1]:18080 能解析，回写时保留方括号', () {
      final ep = Config.parse('[::1]:18080')!;
      expect(ep.hostname, '::1');
      expect(ep.isIpv6, isTrue);
      expect(ep.host, '[::1]:18080');
      // 没写协议 → 用默认开关（TLS），但端口是地址里写死的
      expect(ep.tls, isTrue);
      expect(ep.httpBase, 'https://[::1]:18080');
      // 显式写 http 才降级为明文
      final plain = Config.parse('http://[::1]:18080')!;
      expect(plain.tls, isFalse);
      expect(plain.httpBase, 'http://[::1]:18080');
    });

    test('显式协议 + IPv6 + 默认端口', () {
      final ep = Config.parse('https://[2001:db8::1]')!;
      expect(ep.host, '[2001:db8::1]:443');
      expect(ep.wsBase, 'wss://[2001:db8::1]:443');
    });

    test('不带方括号的 ::1 判非法，不猜', () {
      expect(Config.parse('::1'), isNull);
      expect(Config.parse('[::1'), isNull);
    });
  });

  group('端口范围 1..65535', () {
    test('边界值', () {
      expect(Config.parse('host:1', fallbackTls: false)!.port, 1);
      expect(Config.parse('host:65535', fallbackTls: false)!.port, 65535);
    });

    test('越界端口判非法', () {
      expect(Config.parse('host:65536'), isNull);
      expect(Config.parse('host:99999'), isNull);
      // `host:0` 在 Uri 里等同"没写端口"，按默认端口处理，不算越界
      expect(Config.parse('https://host:0')!.port, 443);
    });

    test('端口不是数字判非法', () {
      expect(Config.parse('host:abc'), isNull);
      expect(Config.parse('host:-1'), isNull);
    });
  });

  group('非法输入', () {
    test('空串 / 只有空白 / 只有斜杠', () {
      expect(Config.parse(''), isNull);
      expect(Config.parse('   '), isNull);
      expect(Config.parse('///'), isNull);
    });

    test('不认识的协议', () {
      expect(Config.parse('ftp://host'), isNull);
      expect(Config.parse('gopher://host:70'), isNull);
      expect(Config.parse('://host'), isNull);
    });

    test('主机名里带空格 / 带 userinfo', () {
      expect(Config.parse('a b:80'), isNull);
      expect(Config.parse('user@host:80'), isNull);
      expect(Config.parse('-bad:80'), isNull);
    });
  });

  group('兼容老调用点', () {
    test('normalizeHost 返回 host:port，非法输入返回空串', () {
      expect(Config.normalizeHost('  https://Example.com/  '), 'example.com:443');
      expect(Config.normalizeHost('192.168.1.10', tls: false), '192.168.1.10:18080');
      expect(Config.normalizeHost('a b:80'), isEmpty);
    });

    test('looksValid 就是 parse 成功与否', () {
      expect(Config.looksValid('192.168.1.10:18080'), isTrue);
      expect(Config.looksValid('192.168.1.10'), isTrue);
      expect(Config.looksValid('[::1]:18080'), isTrue);
      expect(Config.looksValid('192.168.1.10:70000'), isFalse);
      expect(Config.looksValid(''), isFalse);
    });

    test('默认值本身可解析：127.0.0.1:18080（默认值自带显式 http）', () {
      expect(Config.host, '127.0.0.1:18080');
      expect(Config.httpBase, 'http://127.0.0.1:18080');
      expect(Config.wsBase, 'ws://127.0.0.1:18080');
      expect(Config.tls, isFalse);
    });
  });
}
