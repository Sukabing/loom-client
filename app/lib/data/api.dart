import 'package:dio/dio.dart';

import '../core/config.dart';
import 'models.dart';

/// 错误分类 —— 这个区分是这个 App 不锁人的关键。
///
/// `network` 表示"连不上"，**绝不能**等同于"登录失效"。
/// 地铁里没信号就让人重新登录，是最招人烦的做法。
enum ApiErrorKind {
  /// 超时、DNS、连接被拒、断网 —— 保留本地登录态，进离线模式
  network,

  /// 401 —— token 过期或无效，确实需要重登
  unauthorized,

  /// 403 —— 设备不匹配、密钥被吊销，需要重登且提示原因
  forbidden,

  /// 4xx/5xx 业务错误 —— 不清登录态
  business,
}

class ApiResult {
  final bool ok;
  final Map<String, dynamic>? data;
  final String? message;
  final int? statusCode;
  final ApiErrorKind kind;

  const ApiResult._({
    required this.ok,
    this.data,
    this.message,
    this.statusCode,
    this.kind = ApiErrorKind.business,
  });

  factory ApiResult.success(Map<String, dynamic> d) =>
      ApiResult._(ok: true, data: d, statusCode: 200);

  factory ApiResult.failure(String msg, int? code, ApiErrorKind kind) =>
      ApiResult._(ok: false, message: msg, statusCode: code, kind: kind);

  /// 是否应当清除本地登录态
  bool get shouldLogout =>
      kind == ApiErrorKind.unauthorized || kind == ApiErrorKind.forbidden;
}

/// 一次请求要用的全部可变状态：服务器完整地址、token、设备 ID。
///
/// 这三样在运行期都会变（切服务器、换账号、设备被踢）。一次图片加载里
/// 有好几处 await，如果每处 await 之后再读「当前值」，中途切服就会拿 A 的
/// token 和设备 ID 打到 B 上。所以在发起的那一刻抓一份快照，之后只认快照。
class ApiBinding {
  final String baseUrl;
  final String? token;
  final String? deviceId;

  const ApiBinding({required this.baseUrl, this.token, this.deviceId});

  /// 只换 token，地址和设备 ID 不动。
  ///
  /// 传 null 是「这次请求明确不带 token」，而不是「随便拿个当前 token 兜底」：
  /// 发起时没登录，就不该在排队期间继承新账号的登录凭据。
  ApiBinding withToken(String? token) =>
      ApiBinding(baseUrl: baseUrl, token: token, deviceId: deviceId);

  @override
  String toString() =>
      'ApiBinding($baseUrl, token: ${token == null || token!.isEmpty ? 'none' : 'set'}, '
      'device: ${deviceId ?? 'none'})';
}

class Api {
  late final Dio _dio;
  String? _token;
  String? _deviceId;

  Api() {
    _dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 12),
      sendTimeout: const Duration(seconds: 12),
      contentType: 'application/json',
      validateStatus: (_) => true, // 自己判状态码，别让 dio 抛异常
    ));
  }

  /// 保留给旧调用点。请求现在都用绝对 URL 并在发起时固定凭据，
  /// 不再依赖共享的 `BaseOptions.baseUrl`。
  void configure() {}

  /// 抓一份「现在」的绑定快照：服务器完整地址 + 当前 token + 当前设备 ID。
  ///
  /// 调用方要在多个 await 之间保持一致时（图片缓存目录查找、排队下载），
  /// 在入口抓一次，之后一路传下去。
  ApiBinding bindRequest() => ApiBinding(
        baseUrl: Config.httpBase,
        token: _token,
        deviceId: _deviceId,
      );

  /// 发起请求：服务器地址和凭据都在这里同步取快照。
  ///
  /// Dio 的 `RequestOptions.uri` 是「发送时才拼」的 getter，共享的
  /// `baseUrl` 中途被改掉，已经排队的旧请求就会改道去新服务器。
  /// 所以每一条请求都用完整 URL，并把当时有效的 token 直接写进请求头，
  /// 之后无论切服务器还是切账号，都不会串。
  ///
  /// [binding] 非空表示调用方在更早的时刻抓了快照：地址、token、设备 ID
  /// 全部以快照为准，一个都不再从实例上读 —— 只绑 token 而地址 / 设备 ID
  /// 还在发送时才取，等于只补了一半。
  Future<Response<T>> _send<T>(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    ResponseType? responseType,
    ProgressCallback? onSendProgress,
    ApiBinding? binding,
  }) {
    final bound = binding ?? bindRequest();
    final base = bound.baseUrl;
    final authToken = bound.token;
    final deviceId = bound.deviceId;
    return _dio.request<T>(
      '$base$path',
      data: data,
      queryParameters: queryParameters,
      onSendProgress: onSendProgress,
      options: Options(
        method: method,
        responseType: responseType,
        headers: {
          if (authToken != null && authToken.isNotEmpty)
            'Authorization': 'Bearer $authToken',
          if (deviceId != null && deviceId.isNotEmpty) 'X-Device-Id': deviceId,
        },
      ),
    );
  }

  void setCredentials({required String token, required String deviceId}) {
    _token = token;
    _deviceId = deviceId;
  }

  void clear() {
    _token = null;
    _deviceId = null;
  }

  ApiErrorKind _classify(DioException e) {
    final code = e.response?.statusCode;
    if (code == null) return ApiErrorKind.network;
    if (code == 401) return ApiErrorKind.unauthorized;
    if (code == 403) return ApiErrorKind.forbidden;
    return ApiErrorKind.business;
  }

  String _messageOf(Response? res, String fallback) {
    final body = res?.data;
    if (body is Map && body['message'] is String) return body['message'] as String;
    return fallback;
  }

  // ─── 认证 ──────────────────────────────────────────────

  /// 登录。客户端只出密钥 + 指纹；device_id 由服务端分配并返回。
  ///
  /// 双栈：旧客户端传 [key]，新客户端传 [customId] + [password]。
  Future<ApiResult> login({
    String? key,
    String? customId,
    String? password,
    required String deviceId,
    required String deviceFingerprint,
    required String deviceName,
    required String platform,
    String deviceClass = '',
  }) async {
    try {
      final r = await _send(
        'POST',
        '/api/auth/login',
        // 登录本身就是「换掉那个 token」：这次请求明确不带旧凭据。
        binding: bindRequest().withToken(null),
        data: {
          if (key != null && key.isNotEmpty) 'key': key,
          if (customId != null && customId.isNotEmpty) 'custom_id': customId,
          if (password != null && password.isNotEmpty) 'password': password,
          'device_uuid': deviceId,
          'device_fp': deviceFingerprint,
          'device_name': deviceName,
          'platform': platform,
          'device_class': deviceClass,
        },
      );
      final body = r.data is Map ? (r.data as Map).cast<String, dynamic>() : <String, dynamic>{};
      if (r.statusCode == 200 && body['token'] != null) {
        return ApiResult.success(body);
      }
      return ApiResult.failure(
        _messageOf(r, '登录失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 登录后拉一次云端资料。
  ///
  /// 账号数据挂在账号上、不挂设备 —— 换设备登录要整份盖回本地，
  /// 不能出现"新设备还是旧头像"这种事。
  Future<ApiResult> bootstrap() async {
    try {
      final r = await _send('GET', '/api/bootstrap');
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '拉取云端资料失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 我自己的登录历史：哪台设备、什么地址、什么时候。
  Future<ApiResult> myLogins() async {
    try {
      final r = await _send('GET', '/api/logins');
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '获取登录记录失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  Future<ApiResult> me() async {
    try {
      final r = await _send('GET', '/api/me');
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '获取资料失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 部分更新个人资料。只传要改的字段——服务端按「字段缺席 = 不改」处理，
  /// 所以"清空签名"（传空串）和"不动签名"（不传）是两件不同的事。
  Future<ApiResult> updateProfile({
    String? customId,
    String? displayName,
    String? avatar,
    String? bio,
    bool? profilePublic,
  }) async {
    final body = <String, dynamic>{};
    if (customId != null) body['custom_id'] = customId;
    if (displayName != null) body['display_name'] = displayName;
    if (avatar != null) body['avatar'] = avatar;
    if (bio != null) body['bio'] = bio;
    if (profilePublic != null) body['profile_public'] = profilePublic;
    if (body.isEmpty) return ApiResult.failure('没有要改的字段', null, ApiErrorKind.business);
    try {
      final r = await _send('PATCH', '/api/me', data: body);
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '保存失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 账号 ID 可用性检查（不写库）。服务端用 409/400 区分占用与格式错误。
  Future<ApiResult> checkCustomID(String value) async {
    try {
      final r = await _send('GET', '/api/ids/check', queryParameters: {'value': value});
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '检查失败'),
        r.statusCode,
        ApiErrorKind.business,
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  Future<ApiResult> rename(String displayName) async {
    try {
      final r = await _send('PATCH', '/api/me', data: {'display_name': displayName});
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '改名失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  // ─── 找人 / 会话 ────────────────────────────────────────

  Future<ApiResult> resolveAlias(String alias) async {
    try {
      final r = await _send('POST', '/api/peers/resolve', data: {'alias': alias});
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '找不到这个人'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 别人的资料页。`uid` 与账号 ID 二选一，服务端两条路由共用同一套渲染。
  Future<ApiResult> userProfile({int? uid, String? alias}) async {
    final path = uid != null
        ? '/api/users/$uid'
        : '/api/users/by-id/${Uri.encodeComponent(alias ?? '')}';
    return _req('GET', path);
  }

  /// 另一个人的在线状态（只读）。
  ///
  /// 契约（服务端并行开发）：`{"uid", "online", "state", "last_seen_at"}`。
  /// 老服务端没有这条路由会返回 404 —— 调用方按「能力不支持」处理，
  /// 不要在这里兜成 online，也不要把 401/403 当成不支持。
  Future<ApiResult> peerOnline(int uid) => _req('GET', '/api/users/$uid/online');

  Future<ApiResult> registerSystemPush(String provider, String registration, String account, String? channel) =>
      _req('PUT', '/api/mobile-push/device', body: {
        'provider': provider, 'token': registration, 'account': account,
        if (channel != null) 'channel': channel,
      });

  Future<ApiResult> unregisterSystemPush() => _req('DELETE', '/api/mobile-push/device');

  Future<ApiResult> conversations() async {
    try {
      final r = await _send('GET', '/api/conversations');
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '获取会话失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  // ─── 通用请求（M1 新增接口都走它，少写重复代码）────────

  Future<ApiResult> _req(String method, String path, {Object? body}) async {
    try {
      final r = await _send(method, path, data: body);
      final data = r.data is Map ? (r.data as Map).cast<String, dynamic>() : <String, dynamic>{};
      if (r.statusCode != null && r.statusCode! >= 200 && r.statusCode! < 300) {
        return ApiResult.success(data);
      }
      return ApiResult.failure(
        _messageOf(r, '请求失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  Future<ApiResult> version() => _req('GET', '/api/version');

  // ─── 服务器状态（只读）────────────────────────────────────

  /// 文件 / 消息 / 资源占用采样。普通客户端也能调。
  Future<ApiResult> serverStatus() => _req('GET', '/api/server/status');

  /// 存储通知（清理计划 / 附件被清理等）。老服务端可能没有这条路由。
  Future<ApiResult> serverNotices({int afterId = 0}) =>
      _req('GET', '/api/server/notices?after_id=$afterId');

  // ─── 正在输入（本轮只发状态，这两个读接口先留着给 UI 用）──

  /// 会话的「正在输入」快照（谁在输入、什么时候开始）。
  ///
  /// 服务端按需实现；本轮界面不展示，留接口给下一轮的头像旁小字。
  Future<ApiResult> typingSnapshot(String cid) =>
      _req('GET', '/api/conversations/$cid/typing');

  /// 服务端能力表，`{"typing": true}`。老服务端没有这个接口，按不支持处理。
  Future<ApiResult> capabilities() => _req('GET', '/api/capabilities');

  Future<ApiResult> pullEvents(int afterId) =>
      _req('GET', '/api/sync/events?after_id=$afterId');

  // ─── 好友 ──────────────────────────────────────────────

  Future<ApiResult> friends() => _req('GET', '/api/friends');

  Future<ApiResult> friendRequests() => _req('GET', '/api/friends/requests');

  Future<ApiResult> sendFriendRequest({int? toUid, String? alias, String? message}) =>
      _req('POST', '/api/friends/requests',
          body: {
            if (toUid != null) 'to_uid': toUid,
            if (alias != null) 'alias': alias,
            if (message != null) 'message': message,
          });

  Future<ApiResult> acceptFriendRequest(int id) =>
      _req('POST', '/api/friends/requests/$id/accept');

  Future<ApiResult> rejectFriendRequest(int id) =>
      _req('POST', '/api/friends/requests/$id/reject');

  Future<ApiResult> deleteFriend(int uid) => _req('DELETE', '/api/friends/$uid');

  Future<ApiResult> patchFriend(int uid, {String? remark, bool? starred, bool? muted}) =>
      _req('PATCH', '/api/friends/$uid', body: {
        if (remark != null) 'remark': remark,
        if (starred != null) 'is_starred': starred,
        if (muted != null) 'is_muted': muted,
      });

  // ─── 黑名单 ────────────────────────────────────────────

  Future<ApiResult> blocks() => _req('GET', '/api/blocks');
  Future<ApiResult> block({int? uid, String? alias}) =>
      _req('POST', '/api/blocks', body: {
        if (uid != null) 'uid': uid,
        if (alias != null) 'alias': alias,
      });
  Future<ApiResult> unblock(int uid) => _req('DELETE', '/api/blocks/$uid');

  // ─── 会话状态 ──────────────────────────────────────────

  Future<ApiResult> markRead(String cid, int seq) =>
      _req('POST', '/api/conversations/$cid/read', body: {'seq': seq});

  Future<ApiResult> patchConversation(String cid,
          {bool? pinned, bool? muted, bool? hidden}) =>
      _req('PATCH', '/api/conversations/$cid',
          body: {
            if (pinned != null) 'is_pinned': pinned,
            if (muted != null) 'is_muted': muted,
            if (hidden != null) 'hidden': hidden,
          });

  // ─── 群 ────────────────────────────────────────────────

  Future<ApiResult> groups() => _req('GET', '/api/groups');

  Future<ApiResult> createGroup(String name, {List<int>? members}) =>
      _req('POST', '/api/groups', body: {
        'name': name,
        if (members != null) 'members': members,
      });

  Future<ApiResult> group(int id) => _req('GET', '/api/groups/$id');

  Future<ApiResult> groupMembers(int id) => _req('GET', '/api/groups/$id/members');

  /// 我收到的待处理群邀请
  Future<ApiResult> groupInvites() => _req('GET', '/api/group-invites');

  Future<ApiResult> acceptGroupInvite(int id) =>
      _req('POST', '/api/group-invites/$id/accept');

  Future<ApiResult> rejectGroupInvite(int id) =>
      _req('POST', '/api/group-invites/$id/reject');

  Future<ApiResult> patchGroup(int id, {String? name, String? notice, String? avatar}) =>
      _req('PATCH', '/api/groups/$id', body: {
        if (name != null) 'name': name,
        if (notice != null) 'notice': notice,
        if (avatar != null) 'avatar': avatar,
      });

  Future<ApiResult> inviteMembers(int id, {List<int>? uids, List<String>? aliases}) =>
      _req('POST', '/api/groups/$id/members', body: {
        if (uids != null) 'members': uids,
        if (aliases != null) 'aliases': aliases,
      });

  Future<ApiResult> kickMember(int id, int uid, {bool blacklist = false}) =>
      _req('DELETE', '/api/groups/$id/members/$uid${blacklist ? "?blacklist=1" : ""}');

  Future<ApiResult> leaveGroup(int id) => _req('POST', '/api/groups/$id/leave');

  Future<ApiResult> setAdmin(int id, int uid, bool on) =>
      _req('POST', '/api/groups/$id/admins', body: {'uid': uid, 'on': on});

  Future<ApiResult> muteMember(int id, int uid, int durationSec) =>
      _req('POST', '/api/groups/$id/mute',
          body: {'uid': uid, 'duration_sec': durationSec});

  Future<ApiResult> muteAll(int id, bool on) =>
      _req('POST', '/api/groups/$id/mute-all', body: {'on': on});

  Future<ApiResult> dismissGroup(int id) => _req('DELETE', '/api/groups/$id');

  // ─── 撤回 ──────────────────────────────────────────────

  Future<ApiResult> editMessage(ChatMessage message, String text) => _req(
        'PATCH', '/api/conversations/${Uri.encodeComponent(message.cid)}/messages/${message.serverId}',
        body: {'text': text, 'edited_at': message.editedAt},
      );

  Future<ApiResult> getMessage(String cid, int id) =>
      _req('GET', '/api/conversations/${Uri.encodeComponent(cid)}/messages/$id');

  Future<ApiResult> searchMessages(String cid, String text, {required bool attachments, int? before}) {
    final params = Uri(queryParameters: {
      'q': text,
      'scope': attachments ? 'attachments' : 'text',
      if (before != null) 'before_seq': '$before',
    }).query;
    return _req('GET', '/api/conversations/${Uri.encodeComponent(cid)}/messages/search?$params');
  }

  Future<ApiResult> recallMessage(String cid, int msgId) =>
      _req('POST', '/api/messages/$msgId/recall?cid=$cid');

  // ─── 空间 ──────────────────────────────────────────────

  /// 动态列表。`authorUid` 传了就是「只看这个人的空间」（资料页用）。
  Future<ApiResult> feed({int beforeId = 0, String scope = 'all', int authorUid = 0}) {
    final extra = authorUid > 0 ? '&author_uid=$authorUid' : '';
    return _req('GET', '/api/posts?before_id=$beforeId&scope=$scope$extra');
  }

  Future<ApiResult> createPost(String content,
          {List<String> images = const [], int visibility = 1}) =>
      _req('POST', '/api/posts', body: {
        'content': content,
        'images': images,
        'visibility': visibility,
      });

  Future<ApiResult> deletePost(int id) => _req('DELETE', '/api/posts/$id');

  Future<ApiResult> toggleLike(int id) =>
      _req('POST', '/api/posts/$id/like');

  Future<ApiResult> comments(int id) => _req('GET', '/api/posts/$id/comments');

  Future<ApiResult> addComment(int id, String content, {int? replyTo}) =>
      _req('POST', '/api/posts/$id/comments', body: {
        'content': content,
        if (replyTo != null) 'reply_to': replyTo,
      });

  Future<ApiResult> deleteComment(int id) =>
      _req('DELETE', '/api/comments/$id');

  // ─── 文件 ──────────────────────────────────────────────

  /// 秒传检查。命中就不用上传了。
  Future<ApiResult> fileCheck(String md5, int size) =>
      _req('POST', '/api/files/check', body: {'md5': md5, 'size': size});

  /// 上传。onProgress 回调 0.0~1.0。
  Future<ApiResult> uploadFile(
    String path, {
    String? md5,
    int? width,
    int? height,
    int? duration,
    void Function(double)? onProgress,
  }) async {
    try {
      final form = FormData.fromMap({
        'file': await MultipartFile.fromFile(path),
        if (md5 != null) 'md5': md5,
        if (width != null) 'width': '$width',
        if (height != null) 'height': '$height',
        if (duration != null) 'duration': '$duration',
      });
      final r = await _send(
        'POST',
        '/api/files',
        data: form,
        onSendProgress: (sent, total) {
          if (total > 0 && onProgress != null) onProgress(sent / total);
        },
      );
      final data = r.data is Map ? (r.data as Map).cast<String, dynamic>() : <String, dynamic>{};
      if (r.statusCode == 200) return ApiResult.success(data);
      return ApiResult.failure('上传失败', r.statusCode, ApiErrorKind.business);
    } on DioException catch (e) {
      return ApiResult.failure('上传失败：无法连接服务器', null, _classify(e));
    }
  }

  /// 带状态码的下载：404/410 用来区分「附件已清理」和「网络失败」。
  ///
  /// [binding] 是调用方在**发起加载那一刻**抓的完整快照（服务器地址 + token +
  /// 设备 ID）。图片缓存要按账号落盘，而从排队到真正发请求之间可能已经切服
  /// 切号，所以这里一个字段都不再从当前状态读。
  ///
  /// 只给 [token] 时按当前地址 / 设备 ID 现抓一份；[token] 为 null 表示
  /// 发起时未登录，下载就保持无 token，不继承之后登录的凭据。
  Future<({List<int>? bytes, int? status})> downloadFileWithStatus(
    String fileId, {
    String? token,
    ApiBinding? binding,
  }) async {
    try {
      final response = await _send<List<int>>(
        'GET',
        '/api/files/${Uri.encodeComponent(fileId)}',
        responseType: ResponseType.bytes,
        binding: binding ?? bindRequest().withToken(token),
      );
      return (bytes: response.statusCode == 200 ? response.data : null, status: response.statusCode);
    } on DioException catch (e) {
      return (bytes: null, status: e.response?.statusCode);
    }
  }

  Future<List<int>?> downloadFile(String fileId) async {
    try {
      final response = await _send<List<int>>(
        'GET',
        '/api/files/${Uri.encodeComponent(fileId)}',
        responseType: ResponseType.bytes,
      );
      return response.statusCode == 200 ? response.data : null;
    } on DioException {
      return null;
    }
  }

  /// 文件下载地址（带 token，走 header 拿不到，所以用 query 传）
  String fileUrl(String fileId) => '${Config.httpBase}/api/files/$fileId';

  Map<String, String> authHeaders({String? deviceId}) => {
        if (_token != null) 'Authorization': 'Bearer $_token',
        if (deviceId != null && deviceId.isNotEmpty) 'X-Device-Id': deviceId,
      };

  // ─── 设备 ──────────────────────────────────────────────

  Future<ApiResult> devices() => _req('GET', '/api/devices');
  Future<ApiResult> removeDevice(String id) => _req('DELETE', '/api/devices/$id');

  Future<ApiResult> messages(String cid, {int afterSeq = 0}) async {
    try {
      final r = await _send(
        'GET',
        '/api/conversations/$cid/messages',
        queryParameters: {'after_seq': afterSeq},
      );
      if (r.statusCode == 200 && r.data is Map) {
        return ApiResult.success((r.data as Map).cast<String, dynamic>());
      }
      return ApiResult.failure(
        _messageOf(r, '获取消息失败'),
        r.statusCode,
        r.statusCode == 401
            ? ApiErrorKind.unauthorized
            : (r.statusCode == 403 ? ApiErrorKind.forbidden : ApiErrorKind.business),
      );
    } on DioException catch (e) {
      return ApiResult.failure('无法连接服务器', null, _classify(e));
    }
  }

  /// 分页拉历史（新契约）。
  ///
  ///   · 首屏：`?limit=10&latest=1` → 最近 10 条 + `has_more`
  ///   · 更早：`?limit=10&before_seq=<当前最早 seq>` → 上一页 + `has_more`
  ///
  /// 老服务端会忽略这几个参数、按老样子返回 `{messages, max_seq}`（没有
  /// `has_more`），调用方看到没有 `has_more` 就回退到 `after_seq` 全量模式。
  Future<ApiResult> messagesPage(
    String cid, {
    int limit = 10,
    bool latest = false,
    int? beforeSeq,
  }) {
    final query = StringBuffer('?limit=$limit');
    if (latest) query.write('&latest=1');
    if (beforeSeq != null) query.write('&before_seq=$beforeSeq');
    return _req('GET', '/api/conversations/$cid/messages$query');
  }
}
