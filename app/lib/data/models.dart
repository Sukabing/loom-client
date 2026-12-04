/// 数据模型
///
/// 关键设计：DisplayName 是纯显示名，可重复、可改、没有任何 ID 语义。
/// 唯一能用来"找一个人"的是 Alias（公开短码，4 位），由管理员随密钥一起分发。
library;

import 'dart:convert';

/// 消息类型，和服务端约定一致
class MsgKind {
  static const text = 1;
  static const image = 2;
  static const voice = 3;
  static const video = 4;
  static const file = 5;
}

/// 单条消息在本地的状态 —— 对应 02 文档的 SM-11
enum MsgState {
  sending, // 已乐观插入本地，等 ack
  sent, // 收到 ack，有 server_id 和 seq
  failed, // 重试耗尽或服务端拒绝
  queued, // 表情包等待连接或上传
}

class Me {
  final int uid;
  final String alias;
  /// 用户自选的公开账号 ID；空串表示还没领取。
  final String customId;
  /// 下次允许修改 ID 的时间（毫秒）；0 表示没有冷却。
  final int customIdNextChangeAt;
  final String displayName;
  final String avatar;
  final String bio;
  final String deviceName;
  final String platform;
  final int status;

  /// 资料是否公开给别人看。关掉之后别人只看得到别名。
  final bool profilePublic;

  const Me({
    required this.uid,
    required this.alias,
    this.customId = '',
    this.customIdNextChangeAt = 0,
    required this.displayName,
    this.avatar = '',
    this.bio = '',
    required this.deviceName,
    required this.platform,
    required this.status,
    this.profilePublic = true,
  });

  factory Me.fromJson(Map<String, dynamic> j) => Me(
        uid: j['uid'] as int,
        alias: j['alias'] as String? ?? '',
        customId: j['custom_id'] as String? ?? '',
        customIdNextChangeAt: j['custom_id_next_change_at'] as int? ?? 0,
        displayName: j['display_name'] as String? ?? '',
        avatar: j['avatar'] as String? ?? '',
        bio: j['bio'] as String? ?? '',
        deviceName: j['device_name'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        status: j['status'] as int? ?? 0,
        profilePublic: j['profile_public'] as bool? ?? true,
      );

  Me copyWith({String? customId, String? displayName, String? avatar, String? bio, bool? profilePublic}) => Me(
        uid: uid,
        alias: alias,
        customId: customId ?? this.customId,
        customIdNextChangeAt: customIdNextChangeAt,
        displayName: displayName ?? this.displayName,
        avatar: avatar ?? this.avatar,
        bio: bio ?? this.bio,
        deviceName: deviceName,
        platform: platform,
        status: status,
        profilePublic: profilePublic ?? this.profilePublic,
      );
}

/// 别人的资料页（服务端 `/api/users/{uid}` 的形状）。
///
/// 和 Me 的区别：这里没有设备信息，多两个判断字段 ——
/// `isSelf`（是不是自己）、`friend`（能不能发消息）、`public`（对方开没开公开）。
/// 对方关掉公开时 `displayName`/`avatar`/`bio` 会是空的，这不是错误，
/// UI 要按「未公开」来渲染，而不是当成「没填」。
class UserProfile {
  final int uid;
  final String alias;
  final String customId;
  final String displayName;
  final String avatar;
  final String bio;

  /// 对方的选择本身。
  final bool isPublic;

  final bool isSelf;
  final bool friend;
  final int postCount;
  final int createdAt;

  const UserProfile({
    required this.uid,
    required this.alias,
    this.customId = '',
    required this.displayName,
    this.avatar = '',
    this.bio = '',
    this.isPublic = true,
    this.isSelf = false,
    this.friend = false,
    this.postCount = 0,
    this.createdAt = 0,
  });

  factory UserProfile.fromJson(Map<String, dynamic> j) => UserProfile(
        uid: j['uid'] as int? ?? 0,
        alias: j['alias'] as String? ?? '',
        customId: j['custom_id'] as String? ?? '',
        displayName: j['display_name'] as String? ?? '',
        avatar: j['avatar'] as String? ?? '',
        bio: j['bio'] as String? ?? '',
        isPublic: j['public'] as bool? ?? true,
        isSelf: j['is_self'] as bool? ?? false,
        friend: j['friend'] as bool? ?? false,
        postCount: j['post_count'] as int? ?? 0,
        createdAt: j['created_at'] as int? ?? 0,
      );

  /// 对外展示的账号名：只认自选 ID；没领取就是空串。
  String get handle => customId;

  /// 列表/标题上该显示什么：没公开就用账号名兜底，不再退回旧短码。
  String get shownName => displayName.isNotEmpty
      ? displayName
      : (isPublic ? (handle.isNotEmpty ? handle : '请先设置账号 ID') : '未公开资料');
}

class Peer {
  final int uid;
  final String alias;
  final String customId;
  final String displayName;

  /// 对外账号名：只认自选 ID。
  String get handle => customId;

  const Peer({
    required this.uid,
    required this.alias,
    this.customId = '',
    required this.displayName,
  });

  factory Peer.fromJson(Map<String, dynamic> j) => Peer(
        uid: j['uid'] as int,
        alias: j['alias'] as String? ?? '',
        customId: j['custom_id'] as String? ?? '',
        displayName: j['display_name'] as String? ?? '',
      );
}

class Conversation {
  final String id;
  final int peerUid;
  final String peerAlias;
  final String peerCustomId;
  final String peerName;
  final String peerAvatar;
  final String lastText;
  final int lastTime;
  final int lastSeq;

  // M2：群会话
  final int kind; // 1 单聊 2 群聊
  final int memberCount;
  final int myRole; // 0 成员 1 管理员 2 群主

  /// 群号与公告：群设置页要显示。会话列表接口不返回，所以可能为空 ——
  /// 空的时候设置页会退回用 gid 和「点开填写」。
  final String groupNo;
  /// 群短码（对外标识，外部接入方用它引用群）
  final String groupAlias;
  final String notice;

  // M1：会话状态由服务端下发
  final int unread;
  final int lastReadSeq;
  final bool isPinned;
  final bool isMuted;

  const Conversation({
    required this.id,
    required this.peerUid,
    required this.peerAlias,
    this.peerCustomId = '',
    required this.peerName,
    this.peerAvatar = '',
    required this.lastText,
    required this.lastTime,
    required this.lastSeq,
    this.unread = 0,
    this.lastReadSeq = 0,
    this.isPinned = false,
    this.isMuted = false,
    this.kind = 1,
    this.memberCount = 0,
    this.myRole = 0,
    this.groupNo = '',
    this.groupAlias = '',
    this.notice = '',
  });

  bool get isGroup => kind == 2;
  bool get canRecallOthers => isGroup && myRole >= 1;

  factory Conversation.fromJson(Map<String, dynamic> j) => Conversation(
        id: j['id'] as String,
        peerUid: j['peer_uid'] as int? ?? 0,
        peerAlias: j['peer_alias'] as String? ?? '',
        peerCustomId: j['peer_custom_id'] as String? ?? '',
        peerName: j['peer_name'] as String? ?? '',
        peerAvatar: j['peer_avatar'] as String? ?? '',
        lastText: j['last_text'] as String? ?? '',
        lastTime: j['last_time'] as int? ?? 0,
        lastSeq: j['last_seq'] as int? ?? 0,
        unread: j['unread'] as int? ?? 0,
        lastReadSeq: j['last_read_seq'] as int? ?? 0,
        isPinned: (j['is_pinned'] as bool?) ?? false,
        isMuted: (j['is_muted'] as bool?) ?? false,
        kind: j['kind'] as int? ?? 1,
        memberCount: j['member_count'] as int? ?? 0,
        myRole: j['my_role'] as int? ?? 0,
        groupNo: j['group_no'] as String? ?? '',
        groupAlias: j['alias'] as String? ?? '',
        notice: j['notice'] as String? ?? '',
      );

  /// 从本地 SQLite 的 `convs` 行还原会话。
  ///
  /// 放在模型层而不是 db 层：这是唯一一处「一行数据 → 一个对象」的映射，
  /// 列表和单条查询都调它，因此也只可能漏一次字段。上一版把它抄成两份，
  /// 结果两份都漏了 `kind` —— 群在落盘之后全部变回单聊。
  factory Conversation.fromRow(Map<String, Object?> r) {
    final cid = (r['cid'] as String?) ?? '';
    final rawKind = (r['kind'] as int?) ?? 0;
    return Conversation(
      id: cid,
      peerUid: (r['peer_uid'] as int?) ?? 0,
      peerAlias: (r['peer_alias'] as String?) ?? '',
      peerName: (r['peer_name'] as String?) ?? '',
      peerAvatar: (r['peer_avatar'] as String?) ?? '',
      lastText: (r['last_text'] as String?) ?? '',
      lastTime: (r['last_time'] as int?) ?? 0,
      lastSeq: (r['last_seq'] as int?) ?? 0,
      unread: (r['unread'] as int?) ?? 0,
      lastReadSeq: (r['last_read_seq'] as int?) ?? 0,
      isPinned: ((r['is_pinned'] as int?) ?? 0) == 1,
      isMuted: ((r['is_muted'] as int?) ?? 0) == 1,
      // kind 为 0/缺失时按 cid 前缀兜底：grp_ 开头的就是群。
      // 老库升级上来 kind 列是默认值，靠这一条也能站住。
      kind: rawKind != 0 ? rawKind : (cid.startsWith('grp_') ? 2 : 1),
      memberCount: (r['member_count'] as int?) ?? 0,
      myRole: (r['my_role'] as int?) ?? 0,
      groupNo: (r['group_no'] as String?) ?? '',
      groupAlias: (r['group_alias'] as String?) ?? '',
      notice: (r['notice'] as String?) ?? '',
    );
  }

  Conversation copyWith({
    int? unread,
    int? lastReadSeq,
    bool? isPinned,
    bool? isMuted,
    String? lastText,
    int? lastTime,
    int? lastSeq,
  }) =>
      Conversation(
        id: id,
        peerUid: peerUid,
        peerAlias: peerAlias,
        peerCustomId: peerCustomId,
        peerName: peerName,
        peerAvatar: peerAvatar,
        lastText: lastText ?? this.lastText,
        lastTime: lastTime ?? this.lastTime,
        lastSeq: lastSeq ?? this.lastSeq,
        unread: unread ?? this.unread,
        lastReadSeq: lastReadSeq ?? this.lastReadSeq,
        isPinned: isPinned ?? this.isPinned,
        isMuted: isMuted ?? this.isMuted,
        kind: kind,
        memberCount: memberCount,
        myRole: myRole,
      );
}

/// 好友关系里的一台设备上的人
class Friend {
  final int uid;
  final String alias;
  final String customId;
  final String displayName;
  final String avatar;
  final String remark;
  final bool isStarred;
  final bool isMuted;

  const Friend({
    required this.uid,
    required this.alias,
    this.customId = '',
    required this.displayName,
    this.avatar = '',
    this.remark = '',
    this.isStarred = false,
    this.isMuted = false,
  });

  /// 对外账号名：只认自选 ID。
  String get handle => customId;

  /// 界面上显示的名字：有备注用备注；没 ID 时明确提示去设置。
  String get shownName => remark.isNotEmpty
      ? remark
      : (displayName.isNotEmpty ? displayName : (handle.isNotEmpty ? handle : '请先设置账号 ID'));

  factory Friend.fromJson(Map<String, dynamic> j) => Friend(
        uid: j['uid'] as int,
        alias: j['alias'] as String? ?? '',
        customId: j['custom_id'] as String? ?? '',
        displayName: j['display_name'] as String? ?? '',
        avatar: j['avatar'] as String? ?? '',
        remark: j['remark'] as String? ?? '',
        isStarred: (j['is_starred'] as bool?) ?? false,
        isMuted: (j['is_muted'] as bool?) ?? false,
      );
}

/// 好友申请（出去的、进来的都在这）
class FriendRequest {
  final int id;
  final int fromUid;
  final int toUid;
  final String fromAlias;
  final String fromCustomId;
  final String fromName;
  final String message;
  final int status; // 0 待处理 1 同意 2 拒绝
  final int createdAt;

  const FriendRequest({
    required this.id,
    required this.fromUid,
    required this.toUid,
    required this.fromAlias,
    this.fromCustomId = '',
    required this.fromName,
    required this.message,
    required this.status,
    required this.createdAt,
  });

  bool get pending => status == 0;

  factory FriendRequest.fromJson(Map<String, dynamic> j) => FriendRequest(
        id: j['id'] as int,
        fromUid: j['from_uid'] as int? ?? 0,
        toUid: j['to_uid'] as int? ?? 0,
        fromAlias: j['from_alias'] as String? ?? '',
        fromCustomId: j['from_custom_id'] as String? ?? '',
        fromName: j['from_name'] as String? ?? '',
        message: j['message'] as String? ?? '',
        status: j['status'] as int? ?? 0,
        createdAt: j['created_at'] as int? ?? 0,
      );
}

class ChatMessage {
  final String clientMsgId;
  final int? serverId;
  final String cid;
  final int seq;
  final int fromUid;
  final int kind;
  final String content;
  final int createdAt;
  final MsgState state;
  final bool recalled;
  final int editedAt;

  /// 发送者名字 / 头像：群聊气泡直接用它渲染，不用再查成员表。
  /// 服务端 join users 得来；对方关掉资料公开时头像为空。
  final String fromName;
  final String fromAvatar;

  const ChatMessage({
    required this.clientMsgId,
    this.serverId,
    required this.cid,
    required this.seq,
    required this.fromUid,
    required this.content,
    required this.createdAt,
    required this.state,
    this.kind = MsgKind.text,
    this.recalled = false,
    this.editedAt = 0,
    this.fromName = '',
    this.fromAvatar = '',
  });

  String get displayText => displayMessageText(content);

  static String displayMessageText(String content) {
    if (!content.startsWith('{')) return content;
    try {
      final value = jsonDecode(content);
      if (value is Map) {
        // 附件优先：图片/文件的 text 是说明文字，气泡主体应该是附件名。
        if (value['file_id'] is String) {
          final name = value['name'];
          return name is String && name.isNotEmpty ? '[附件] $name' : '[附件]';
        }
        // 以前这里要求 at 必须是 List，只带 text/reply_to/quote 的结构化消息
        // 会被整串 JSON 显示在气泡里。发送方不写 at 不该影响读正文。
        if (value['text'] is String) return value['text'] as String;
      }
    } catch (_) {}
    return content;
  }

  /// 富媒体消息的 file_id
  String? get fileId {
    if (kind == MsgKind.text) return null;
    try {
      final j = jsonDecode(content);
      if (j is Map) return j['file_id'] as String?;
    } catch (_) {}
    return null;
  }

  bool get isMine => false; // 由 UI 层结合 me.uid 判断

  ChatMessage copyWith({
    int? serverId,
    int? seq,
    MsgState? state,
    bool? recalled,
  }) =>
      ChatMessage(
        clientMsgId: clientMsgId,
        serverId: serverId ?? this.serverId,
        cid: cid,
        seq: seq ?? this.seq,
        fromUid: fromUid,
        content: content,
        createdAt: createdAt,
        state: state ?? this.state,
        kind: kind,
        recalled: recalled ?? this.recalled,
        editedAt: editedAt,
        fromName: fromName,
        fromAvatar: fromAvatar,
      );

  /// 服务端推送 / 拉取回来的消息
  factory ChatMessage.fromServer(Map<String, dynamic> j) => ChatMessage(
        clientMsgId: j['client_msg_id'] as String? ?? 'srv-${j['id']}',
        serverId: j['id'] as int?,
        cid: j['cid'] as String? ?? '',
        seq: j['seq'] as int? ?? 0,
        fromUid: j['from_uid'] as int? ?? 0,
        content: j['content'] as String? ?? '',
        createdAt: j['created_at'] as int? ?? 0,
        state: MsgState.sent,
        kind: j['kind'] as int? ?? 1,
        editedAt: j['edited_at'] as int? ?? 0,
        recalled: (j['status'] as int? ?? 0) == 1,
        fromName: j['from_name'] as String? ?? '',
        fromAvatar: j['from_avatar'] as String? ?? '',
      );

  Map<String, dynamic> toDb(String meUidStr) => {
        'client_msg_id': clientMsgId,
        'server_id': serverId,
        'cid': cid,
        'seq': seq,
        'from_uid': fromUid,
        'content': content,
        'created_at': createdAt,
        'state': state.index,
        'kind': kind,
        'recalled': recalled ? 1 : 0,
        'edited_at': editedAt,
      };
}


/// 空间动态
class Post {
  final int id;
  final int authorUid;
  final String authorName;
  final String authorAlias;
  final String content;
  final List<String> images;
  final int visibility; // 0 好友 1 公开 2 私密
  final int likeCount;
  final int commentCount;
  final bool liked;
  final bool mine;
  final int createdAt;
  final List<PostComment> comments;

  const Post({
    required this.id,
    required this.authorUid,
    required this.authorName,
    required this.authorAlias,
    required this.content,
    required this.images,
    required this.visibility,
    required this.likeCount,
    required this.commentCount,
    required this.liked,
    required this.mine,
    required this.createdAt,
    this.comments = const [],
  });

  Post copyWith({int? likeCount, bool? liked, int? commentCount}) => Post(
        id: id,
        authorUid: authorUid,
        authorName: authorName,
        authorAlias: authorAlias,
        content: content,
        images: images,
        visibility: visibility,
        likeCount: likeCount ?? this.likeCount,
        commentCount: commentCount ?? this.commentCount,
        liked: liked ?? this.liked,
        mine: mine,
        createdAt: createdAt,
        comments: comments,
      );

  factory Post.fromJson(Map<String, dynamic> j) => Post(
        id: j['id'] as int,
        authorUid: j['author_uid'] as int? ?? 0,
        authorName: j['author_name'] as String? ?? '',
        authorAlias: j['author_alias'] as String? ?? '',
        content: j['content'] as String? ?? '',
        images: ((j['images'] as List?) ?? []).cast<String>(),
        visibility: j['visibility'] as int? ?? 0,
        likeCount: j['like_count'] as int? ?? 0,
        commentCount: j['comment_count'] as int? ?? 0,
        liked: (j['liked'] as bool?) ?? false,
        mine: (j['mine'] as bool?) ?? false,
        createdAt: j['created_at'] as int? ?? 0,
        comments: ((j['comments'] as List?) ?? [])
            .map((e) => PostComment.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class PostComment {
  final int id;
  final int postId;
  final int uid;
  final String name;
  final String alias;
  final String content;
  final int createdAt;
  final bool mine;
  final int? replyTo;
  final String replyName;

  const PostComment({
    required this.id,
    required this.postId,
    required this.uid,
    required this.name,
    required this.alias,
    required this.content,
    required this.createdAt,
    required this.mine,
    this.replyTo,
    this.replyName = '',
  });

  factory PostComment.fromJson(Map<String, dynamic> j) => PostComment(
        id: j['id'] as int,
        postId: j['post_id'] as int? ?? 0,
        uid: j['uid'] as int? ?? 0,
        name: j['display_name'] as String? ?? '',
        alias: j['alias'] as String? ?? '',
        content: j['content'] as String? ?? '',
        createdAt: j['created_at'] as int? ?? 0,
        mine: (j['mine'] as bool?) ?? false,
        replyTo: j['reply_to'] as int?,
        replyName: j['reply_name'] as String? ?? '',
      );
}


/// 群详情（`GET /api/groups/{id}` 的形状）。
///
/// 会话列表只给人名和人数，拿不到群号/公告/上限；群设置页要显示这些，
/// 所以进页面时单独拉一次。改名、改公告之后也要重新拉，否则页面上还是旧的。
class GroupInfo {
  final int id;
  /// 群短码（4 字符），外部接入方用它引用群。
  final String alias;
  final String groupNo;
  final String name;
  final String notice;
  final String avatar;
  final int ownerUid;
  final int memberCount;
  final int maxMembers;
  final bool muteAll;
  final int status;
  final int myRole;

  const GroupInfo({
    required this.id,
    this.alias = '',
    this.groupNo = '',
    required this.name,
    this.notice = '',
    this.avatar = '',
    this.ownerUid = 0,
    this.memberCount = 0,
    this.maxMembers = 200,
    this.muteAll = false,
    this.status = 0,
    this.myRole = 0,
  });

  factory GroupInfo.fromJson(Map<String, dynamic> j) => GroupInfo(
        id: j['id'] as int? ?? 0,
        alias: j['alias'] as String? ?? '',
        groupNo: j['group_no'] as String? ?? '',
        name: j['name'] as String? ?? '',
        notice: j['notice'] as String? ?? '',
        avatar: j['avatar'] as String? ?? '',
        ownerUid: j['owner_uid'] as int? ?? 0,
        memberCount: j['member_count'] as int? ?? 0,
        maxMembers: j['max_members'] as int? ?? 200,
        muteAll: j['mute_all'] as bool? ?? false,
        status: j['status'] as int? ?? 0,
        myRole: j['my_role'] as int? ?? 0,
      );

  bool get canManage => myRole >= 1;
  bool get isOwner => myRole == 2;
}

/// 一条群邀请（服务端 `/api/group-invites` 的形状）。
class GroupInvite {
  final int id;
  final int groupId;
  final String groupName;
  final String groupNo;
  final String groupAlias;
  final int fromUid;
  final String fromName;
  final String fromAlias;
  final String fromCustomId;
  final String message;
  final int status;
  final int createdAt;

  const GroupInvite({
    required this.id,
    required this.groupId,
    this.groupName = '',
    this.groupNo = '',
    this.groupAlias = '',
    this.fromUid = 0,
    this.fromName = '',
    this.fromAlias = '',
    this.fromCustomId = '',
    this.message = '',
    this.status = 0,
    this.createdAt = 0,
  });

  String get cid => 'grp_$groupId';
  String get fromHandle => fromCustomId.isNotEmpty ? fromCustomId : '';
  String get fromShownName => fromName.isNotEmpty
      ? fromName
      : (fromHandle.isNotEmpty ? '@$fromHandle' : '请先设置账号 ID');

  factory GroupInvite.fromJson(Map<String, dynamic> j) => GroupInvite(
        id: j['id'] as int? ?? 0,
        groupId: j['group_id'] as int? ?? 0,
        groupName: j['group_name'] as String? ?? '',
        groupNo: j['group_no'] as String? ?? '',
        groupAlias: j['group_alias'] as String? ?? '',
        fromUid: j['from_uid'] as int? ?? 0,
        fromName: j['from_name'] as String? ?? '',
        fromAlias: j['from_alias'] as String? ?? '',
        fromCustomId: j['from_custom_id'] as String? ?? '',
        message: j['message'] as String? ?? '',
        status: j['status'] as int? ?? 0,
        createdAt: j['created_at'] as int? ?? 0,
      );
}

class GroupMember {
  final int uid;
  final String alias;
  final String customId;
  final String name;

  /// 头像 file_id；对方关掉公开时为空。
  final String avatar;
  final int role;
  final int status;
  final int muteUntil;

  const GroupMember({
    required this.uid,
    required this.alias,
    this.customId = '',
    required this.name,
    this.avatar = '',
    required this.role,
    required this.status,
    required this.muteUntil,
  });

  factory GroupMember.fromJson(Map<String, dynamic> j) => GroupMember(
        uid: j['uid'] as int,
        alias: j['alias'] as String? ?? '',
        customId: j['custom_id'] as String? ?? '',
        name: j['display_name'] as String? ?? '',
        avatar: j['avatar'] as String? ?? '',
        role: j['role'] as int? ?? 0,
        status: j['status'] as int? ?? 0,
        muteUntil: j['mute_until'] as int? ?? 0,
      );

  bool get isOwner => role == 2;
  bool get isAdmin => role == 1 || role == 2;
  bool get muted => muteUntil > DateTime.now().millisecondsSinceEpoch;
}
