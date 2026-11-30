import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/models.dart';

/// M5 新增字段的解析测试。
///
/// 重点在「资料没公开」这条：服务端会把显示名/签名/头像都清空，
/// 客户端必须能分清「对方没公开」和「对方没填」，否则界面上就是一片空白。
void main() {
  group('UserProfile', () {
    test('公开时正常解析', () {
      final p = UserProfile.fromJson({
        'uid': 3,
        'alias': 'r53q',
        'display_name': 'arch-desktop',
        'avatar': 'f_abc',
        'bio': '桌面端',
        'public': true,
        'is_self': false,
        'friend': true,
        'post_count': 4,
        'created_at': 1700000000000,
      });
      expect(p.shownName, 'arch-desktop');
      expect(p.avatar, 'f_abc');
      expect(p.friend, isTrue);
      expect(p.isPublic, isTrue);
      expect(p.postCount, 4);
    });

    test('没公开时用「未公开资料」兜底，不显示空白', () {
      final p = UserProfile.fromJson({
        'uid': 3,
        'alias': 'r53q',
        'display_name': '',
        'avatar': '',
        'bio': '',
        'public': false,
        'friend': false,
      });
      expect(p.displayName, isEmpty);
      expect(p.shownName, '未公开资料');
      expect(p.friend, isFalse);
    });

    test('缺字段也不炸（老服务端）', () {
      final p = UserProfile.fromJson({'uid': 1, 'alias': 'a', 'display_name': 'A'});
      expect(p.isPublic, isTrue); // 缺省按公开处理
      expect(p.postCount, 0);
      expect(p.shownName, 'A');
    });
  });

  group('Me.profilePublic', () {
    test('默认 true', () {
      final me = Me.fromJson({
        'uid': 1,
        'alias': 'a001',
        'display_name': 'u',
        'device_name': 'd',
        'platform': 'linux',
        'status': 1,
      });
      expect(me.profilePublic, isTrue);
    });

    test('服务端说 false 就 false，copyWith 能带上', () {
      final me = Me.fromJson({
        'uid': 1,
        'alias': 'a001',
        'display_name': 'u',
        'device_name': 'd',
        'platform': 'linux',
        'status': 1,
        'profile_public': false,
      });
      expect(me.profilePublic, isFalse);
      expect(me.copyWith(profilePublic: true).profilePublic, isTrue);
      // 不改的时候保持原值
      expect(me.copyWith(displayName: 'x').profilePublic, isFalse);
    });
  });

  group('GroupMember', () {
    test('解析头像与角色', () {
      final m = GroupMember.fromJson({
        'uid': 2,
        'alias': 'a003',
        'display_name': '桥',
        'avatar': 'f_1',
        'role': 1,
        'status': 0,
        'mute_until': 0,
      });
      expect(m.avatar, 'f_1');
      expect(m.isAdmin, isTrue);
      expect(m.isOwner, isFalse);
      expect(m.muted, isFalse);
    });

    test('群主既是 owner 也是 admin', () {
      final m = GroupMember.fromJson({'uid': 1, 'alias': 'a', 'display_name': 'A', 'role': 2});
      expect(m.isOwner, isTrue);
      expect(m.isAdmin, isTrue);
    });

    test('禁言中', () {
      final future = DateTime.now().millisecondsSinceEpoch + 60000;
      final m = GroupMember.fromJson({
        'uid': 1,
        'alias': 'a',
        'display_name': 'A',
        'role': 0,
        'mute_until': future,
      });
      expect(m.muted, isTrue);
    });
  });

  group('ChatMessage 的发送者字段', () {
    test('群聊气泡要的 from_name / from_avatar', () {
      final m = ChatMessage.fromServer({
        'id': 7,
        'cid': 'grp_1',
        'seq': 3,
        'from_uid': 2,
        'from_alias': 'a003',
        'from_name': '桥',
        'from_avatar': 'f_2',
        'client_msg_id': 'c1',
        'kind': 1,
        'content': 'hi',
        'created_at': 1700000000000,
        'status': 0,
      });
      expect(m.fromName, '桥');
      expect(m.fromAvatar, 'f_2');
    });

    test('老消息没有这些字段时为空，不抛异常', () {
      final m = ChatMessage.fromServer({
        'id': 8,
        'cid': 'c2c_1_2',
        'seq': 1,
        'from_uid': 1,
        'client_msg_id': 'c2',
        'kind': 1,
        'content': 'x',
        'created_at': 1,
      });
      expect(m.fromName, isEmpty);
      expect(m.fromAvatar, isEmpty);
    });

    test('copyWith 保留发送者信息（已发送回填 state 时不能丢）', () {
      final m = ChatMessage.fromServer({
        'id': 9,
        'cid': 'grp_1',
        'seq': 4,
        'from_uid': 2,
        'from_name': '桥',
        'from_avatar': 'f_9',
        'client_msg_id': 'c3',
        'kind': 1,
        'content': 'y',
        'created_at': 1,
      });
      final sent = m.copyWith(seq: 4, state: MsgState.sent);
      expect(sent.fromName, '桥');
      expect(sent.fromAvatar, 'f_9');
    });
  });

  group('Conversation 的群字段', () {
    test('群号与公告可空', () {
      final c = Conversation.fromJson({
        'id': 'grp_3',
        'peer_uid': 3,
        'peer_alias': '',
        'peer_name': '群',
        'last_text': '',
        'last_time': 0,
        'last_seq': 0,
        'kind': 2,
        'member_count': 5,
        'my_role': 1,
      });
      expect(c.isGroup, isTrue);
      expect(c.myRole, 1);
      expect(c.groupNo, isEmpty);
      expect(c.notice, isEmpty);
      expect(c.canRecallOthers, isTrue);
    });
  });
}
