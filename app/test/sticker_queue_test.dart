import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:loom/data/api.dart';
import 'package:loom/data/db.dart';
import 'package:loom/data/models.dart';
import 'package:loom/data/sticker.dart';
import 'package:loom/data/ws.dart';
import 'package:loom/state/app_state.dart';

class _QueueDb extends LocalDb {
  static const _conversation = Conversation(
    id: 'chat',
    peerUid: 2,
    peerAlias: '',
    peerName: 'Test peer',
    lastText: '',
    lastTime: 0,
    lastSeq: 0,
  );
  final saved = <String, ChatMessage>{};

  @override
  bool get isOpen => true;

  @override
  Future<void> upsertMessage(ChatMessage message) async {
    saved[message.clientMsgId] = message;
  }

  @override
  Future<List<ChatMessage>> queuedStickers() async => saved.values
      .where((message) => message.state == MsgState.queued)
      .toList();

  @override
  Future<void> confirmMessage({
    required String clientMsgId,
    required int serverId,
    required int seq,
  }) async {
    saved[clientMsgId] = saved[clientMsgId]!.copyWith(
      state: MsgState.sent,
      serverId: serverId,
      seq: seq,
    );
  }

  @override
  Future<Conversation?> conversation(String cid) async => _conversation;

  @override
  Future<List<Conversation>> conversations() async => [_conversation];

  @override
  Future<void> touchConversation({
    required String cid,
    required String lastText,
    required int lastTime,
    required int lastSeq,
  }) async {}
}

class _FileCheckApi extends Api {
  @override
  Future<ApiResult> fileCheck(String md5, int size) async => ApiResult.success({
    'hit': true,
    'file': {'id': 'f_example'},
  });
}

class _QueueApp extends AppState {
  final _testApi = _FileCheckApi();
  @override
  Api get api => _testApi;
}

class _QueueSocket extends WsClient {
  _QueueSocket() : super(token: '', deviceId: '');
  final frames = <Map<String, dynamic>>[];

  @override
  WsState get state => WsState.live;

  @override
  Future<Map<String, dynamic>> request(
    int cmd,
    Map<String, dynamic> data,
  ) async {
    frames.add(data);
    return {
      'code': 0,
      'data': {'msg_id': frames.length, 'seq': frames.length},
    };
  }
}

void main() {
  test('offline sticker persists with a stable id and stays queued', () async {
    final app = _QueueApp();
    addTearDown(app.dispose);
    final db = _QueueDb();
    app.db = db;
    app.me = const Me(
      uid: 1,
      alias: '',
      displayName: 'Test',
      deviceName: 'Test',
      platform: 'android',
      status: 1,
    );
    final directory = await Directory.systemTemp.createTemp(
      'loom-queued-sticker',
    );
    final file = await File(
      '${directory.path}/sticker.png',
    ).writeAsString('test');
    addTearDown(directory.delete);
    addTearDown(file.delete);

    final result = await app.sendSticker(
      'chat',
      file.path,
      meta: const StickerMeta(isSticker: true, name: 'Sticker'),
    );
    expect(result, isNull);
    final entry = db.saved.values.single;
    expect(entry.kind, MsgKind.image);
    expect(entry.state, MsgState.queued);
    expect(entry.clientMsgId, isNotEmpty);
    expect(jsonDecode(entry.content)['pending_sticker_path'], file.path);
    expect(app.messagesOf('chat').single.clientMsgId, entry.clientMsgId);

    final socket = _QueueSocket();
    app.ws = socket;
    await app.sendSticker(
      'chat',
      file.path,
      meta: const StickerMeta(isSticker: true, name: 'Second'),
    );
    for (
      var i = 0;
      i < 50 && db.saved.values.any((m) => m.state == MsgState.queued);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(socket.frames.length, 2);
    expect(socket.frames.first['client_msg_id'], entry.clientMsgId);
    expect(socket.frames.first['kind'], MsgKind.image);
    expect(
      socket.frames.first['content'],
      isNot(contains('pending_sticker_path')),
    );
    expect((await db.queuedStickers()).isEmpty, isTrue);
  });
}
