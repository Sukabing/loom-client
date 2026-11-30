// 冒烟测试：不依赖网络和数据库
// 完整端到端在 server/e2e_test.go

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';

import 'package:loom/core/config.dart';
import 'package:loom/data/models.dart';
import 'package:loom/data/db.dart';

void main() {
  test('c2cId 两端一致', () {
    expect(c2cId(1, 2), c2cId(2, 1));
    expect(c2cId(1, 2), 'c2c_1_2');
  });

  test('peerOf 从会话 ID 解出对方', () {
    expect(peerOf('c2c_1_2', 1), 2);
    expect(peerOf('c2c_1_2', 2), 1);
    expect(peerOf('c2c_1_2', 99), 0);
  });

  test('消息状态机：sending -> sent', () {
    const m = ChatMessage(
      clientMsgId: 'cm-1',
      cid: 'c2c_1_2',
      seq: 0,
      fromUid: 1,
      content: '在吗',
      createdAt: 1700000000000,
      state: MsgState.sending,
    );
    final sent = m.copyWith(serverId: 10, seq: 1, state: MsgState.sent);
    expect(sent.state, MsgState.sent);
    expect(sent.seq, 1);
    expect(sent.clientMsgId, 'cm-1');
  });

  test('服务端消息反序列化', () {
    final m = ChatMessage.fromServer({
      'id': 7, 'cid': 'c2c_1_2', 'seq': 3, 'from_uid': 2,
      'client_msg_id': 'cm-9', 'content': '收到', 'created_at': 1700000000000,
    });
    expect(m.seq, 3);
    expect(m.state, MsgState.sent);
  });

  test('服务器地址规范化：没端口按协议补默认端口', () {
    // 带端口不动
    expect(Config.normalizeHost('192.168.1.10:18080'), '192.168.1.10:18080');
    expect(Config.normalizeHost(' http://192.168.1.10:18080/ '), '192.168.1.10:18080');

    // 没端口要补 —— 这是 Tailscale IP 最常踩的坑：
    // 输入 192.0.2.10 如果去连 80 端口，永远连不上。
    // 明文（显式 http / 或者旧的 tls=false 配置）补 18080：
    expect(Config.normalizeHost('http://192.0.2.10'), '192.0.2.10:18080');
    expect(Config.normalizeHost('192.0.2.10', tls: false), '192.0.2.10:18080');
    expect(Config.normalizeHost('192.0.2.10/', tls: false), '192.0.2.10:18080');

    // 默认开关是开 TLS，裸主机补 443（没写协议 = 不知道该明文，按最安全的来）
    expect(Config.normalizeHost('192.0.2.10'), '192.0.2.10:443');

    // https 补 443
    expect(Config.normalizeHost('https://loom.example.com'), 'loom.example.com:443');

    expect(Config.looksValid('192.0.2.10'), isTrue);
    expect(Config.looksValid('不是地址'), isFalse);
  });

  test('主题常量可用', () {
    expect(FThemes.zinc.light, isNotNull);
  });
}
