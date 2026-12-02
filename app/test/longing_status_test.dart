import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:loom/data/longing_status.dart';

void main() {
  test('reads, writes, and clears the authenticated Longing task', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final longing = LongingStatus();
    addTearDown(() => server.close(force: true));
    addTearDown(longing.dispose);
    var task = '在睡觉';
    var rejectWrites = false;
    final requests = <(String, String, String?)>[];
    server.listen((request) async {
      requests.add((
        request.method,
        request.uri.path,
        request.headers.value('x-desire-token'),
      ));
      if (request.method == 'POST') {
        final payload =
            jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        if (rejectWrites || payload['action'] != 'task') {
          request.response.statusCode = 400;
          await request.response.close();
          return;
        }
        task = payload['task'] as String;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'task': task}));
      await request.response.close();
    });

    await longing.connect(
      'http://127.0.0.1:${server.port}/dsh-longing',
      'test-token',
    );
    expect(longing.task, '在睡觉');
    await longing.save('在吃饭');
    expect(longing.task, '在吃饭');
    rejectWrites = true;
    await expectLater(longing.save('离开'), throwsA(isA<Exception>()));
    expect(longing.task, '在吃饭');
    rejectWrites = false;
    await longing.save('');
    expect(longing.task, '');
    expect(requests.map((request) => request.$1), [
      'GET',
      'POST',
      'POST',
      'POST',
    ]);
    expect(requests.map((request) => request.$2).toSet(), {
      '/dsh-longing/api/life',
    });
    expect(requests.map((request) => request.$3).toSet(), {'test-token'});
  });

  test('requires HTTPS outside loopback', () {
    expect(
      () => LongingStatus.endpointFor('http://longing.example.com'),
      throwsFormatException,
    );
    expect(
      LongingStatus.endpointFor('https://longing.example.com/'),
      Uri.parse('https://longing.example.com/dsh-longing/api/life'),
    );
  });
}
