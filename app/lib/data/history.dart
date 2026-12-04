/// 历史消息分页的纯逻辑：解析、合并去重、滚动锚点。
///
/// 这里刻意不碰 sqflite / dio / Flutter 控件：分页最容易出错的几件事
/// （同一条消息在"本地待发 → ack → 实时推送 → 历史页"之间被重复插入、
/// 服务端新旧两版返回格式、前插更早一页后视口跳动）都能用纯函数测。
library;

import 'models.dart';

/// 首屏条数。和服务端契约一致：`?limit=10&latest=1`。
const int historyFirstPageSize = 10;

/// 更早一页的条数：`?limit=10&before_seq=<当前最早 seq>`。
const int historyPageSize = historyFirstPageSize;

/// 一条消息的稳定标识。
///
/// 优先 serverId：本地乐观插入的那条（只有 clientMsgId）和 ack 回来的
/// 同一条（有 serverId + 同一个 clientMsgId）必须能对上。
String messageKey(ChatMessage message) {
  final serverId = message.serverId;
  if (serverId != null && serverId > 0) return 'srv:$serverId';
  return 'cli:${message.clientMsgId}';
}

/// 一页历史（首屏 / 更早一页 / 旧的整段响应都走这里）。
class HistoryPage {
  /// 升序（服务端约定）。
  final List<ChatMessage> messages;

  /// 还有没有更早的。
  final bool hasMoreOlder;

  /// 响应里带了 `has_more` —— 说明服务端支持分页契约。
  ///
  /// 旧服务端会忽略 `limit` / `latest` / `before_seq`，返回老的
  /// `{messages, max_seq}`；这时 [paged] 是 false，调用方要退回旧的
  /// `after_seq` 全量行为，并给用户一次提示。
  final bool paged;

  /// 这一页里最新的 seq（服务端没给 max_seq 时用消息自己算）。
  final int maxSeq;

  const HistoryPage({
    this.messages = const [],
    this.hasMoreOlder = false,
    this.paged = false,
    this.maxSeq = 0,
  });

  static const HistoryPage empty = HistoryPage();

  /// 这一页最早一条的 seq（没有已 ack 的消息时返回 0）。
  int get oldestSeq {
    var oldest = 0;
    for (final message in messages) {
      if (message.seq <= 0) continue;
      if (oldest == 0 || message.seq < oldest) oldest = message.seq;
    }
    return oldest;
  }

  factory HistoryPage.parse(Map<String, dynamic> body) {
    final rows = body['messages'];
    final messages = <ChatMessage>[];
    if (rows is List) {
      for (final row in rows) {
        if (row is Map) {
          messages.add(ChatMessage.fromServer(row.cast<String, dynamic>()));
        }
      }
    }

    // has_more 缺席 = 旧服务端。不能用"默认 true"糊过去：那会把
    // 「服务端不支持分页」误判成「还有更多」。
    final rawHasMore = body['has_more'];
    final paged = rawHasMore != null;
    var maxSeq = body['max_seq'] as int? ?? 0;
    for (final message in messages) {
      if (message.seq > maxSeq) maxSeq = message.seq;
    }
    return HistoryPage(
      messages: messages,
      hasMoreOlder: paged ? _truthy(rawHasMore) : true,
      paged: paged,
      maxSeq: maxSeq,
    );
  }

  static bool _truthy(Object? value) =>
      value == true || value == 1 || value == '1' || value == 'true';
}

/// 每条会话的分页状态。
class HistoryState {
  /// 首屏（本地最近一页）是否已经读过。
  bool initialLoaded = false;

  /// 服务端/本地是否还有更早的消息。
  bool hasMoreOlder = true;

  /// 已经退回旧服务端的全量模式。
  bool legacy = false;

  bool loadingOlder = false;
  String? olderError;

  /// 「服务端不支持历史分页」这条提示还没给用户看过。
  bool legacyNoticePending = false;
}

/// 合并两批消息：按 serverId / clientMsgId 去重，按 (seq, createdAt) 升序。
///
/// 合并顺序是 `first` 在前、`second` 在后；同一条消息以"信息更全"的那份
/// 为准（有 serverId / 已 sent 的胜出），撤回标记取或 —— 撤回是不可逆的。
List<ChatMessage> mergeMessages(
  Iterable<ChatMessage> first,
  Iterable<ChatMessage> second,
) {
  final merged = <ChatMessage>[];
  final byClientId = <String, int>{};
  final byServerId = <int, int>{};

  int? indexOf(ChatMessage message) {
    final byClient = byClientId[message.clientMsgId];
    if (byClient != null) return byClient;
    final serverId = message.serverId;
    if (serverId != null && serverId > 0) return byServerId[serverId];
    return null;
  }

  void remember(ChatMessage message, int index) {
    byClientId[message.clientMsgId] = index;
    final serverId = message.serverId;
    if (serverId != null && serverId > 0) byServerId[serverId] = index;
  }

  void add(ChatMessage message) {
    final at = indexOf(message);
    if (at == null) {
      final index = merged.length;
      merged.add(message);
      remember(message, index);
      return;
    }
    final winner = preferMessage(merged[at], message);
    merged[at] = winner;
    // 两份可能一个只有 clientMsgId、一个有 serverId：两个键都指向同一条。
    remember(winner, at);
    remember(message, at);
  }

  first.forEach(add);
  second.forEach(add);
  merged.sort(compareMessages);
  return merged;
}

/// 同一条消息的两个版本里挑更可信的：已 ack（有 serverId / sent）优先。
ChatMessage preferMessage(ChatMessage current, ChatMessage incoming) {
  final winner = incoming.editedAt != current.editedAt
      ? (incoming.editedAt > current.editedAt ? incoming : current)
      : (_rank(incoming) > _rank(current) ? incoming : current);
  final loser = identical(winner, current) ? incoming : current;
  final seq = winner.seq > loser.seq ? winner.seq : loser.seq;
  return ChatMessage(
    clientMsgId: winner.clientMsgId.isNotEmpty ? winner.clientMsgId : loser.clientMsgId,
    serverId: winner.serverId ?? loser.serverId,
    cid: winner.cid.isNotEmpty ? winner.cid : loser.cid,
    seq: seq,
    fromUid: winner.fromUid != 0 ? winner.fromUid : loser.fromUid,
    kind: winner.kind != 0 ? winner.kind : loser.kind,
    content: winner.content.isNotEmpty ? winner.content : loser.content,
    createdAt: winner.createdAt != 0 ? winner.createdAt : loser.createdAt,
    state: _betterState(winner.state, loser.state),
    recalled: current.recalled || incoming.recalled,
    editedAt: winner.editedAt,
    fromName: winner.fromName.isNotEmpty ? winner.fromName : loser.fromName,
    fromAvatar: winner.fromAvatar.isNotEmpty ? winner.fromAvatar : loser.fromAvatar,
  );
}

int _rank(ChatMessage message) {
  var rank = 0;
  final serverId = message.serverId;
  if (serverId != null && serverId > 0) rank += 2;
  if (message.state == MsgState.sent) rank += 1;
  if (message.seq > 0) rank += 1;
  return rank;
}

MsgState _betterState(MsgState a, MsgState b) {
  int rank(MsgState s) => switch (s) {
        MsgState.sent => 3,
        MsgState.sending => 2,
        MsgState.queued => 2,
        MsgState.failed => 1,
      };
  return rank(a) >= rank(b) ? a : b;
}

/// 排序：已 ack 的按 seq 升序，本地待发（seq=0）永远排在最后。
int compareMessages(ChatMessage a, ChatMessage b) {
  final aPending = a.seq <= 0;
  final bPending = b.seq <= 0;
  if (aPending != bPending) return aPending ? 1 : -1;
  if (a.seq != b.seq) return a.seq.compareTo(b.seq);
  final byTime = a.createdAt.compareTo(b.createdAt);
  if (byTime != 0) return byTime;
  return a.clientMsgId.compareTo(b.clientMsgId);
}

/// 在列表顶部插入更早一页之后，为了"用户正在看的那条不跳"需要的新滚动偏移。
///
/// 只算 extents：列表顶部插入后 `pixels` 不变、`maxScrollExtent` 增加
/// 正好等于插入内容的高度，所以把 `pixels` 加上这段增长即可。
double scrollOffsetAfterPrepend({
  required double pixels,
  required double oldMaxExtent,
  required double newMaxExtent,
}) {
  final growth = newMaxExtent - oldMaxExtent;
  final next = pixels + (growth > 0 ? growth : 0.0);
  if (next <= 0) return 0;
  final limit = newMaxExtent > 0 ? newMaxExtent : 0.0;
  return next > limit ? limit : next;
}
