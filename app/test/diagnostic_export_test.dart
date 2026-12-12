import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/core/diagnostic_export.dart';
import 'package:loom/core/diagnostics.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('loom/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    Diagnostics.clear();
  });

  test('Android receives the entire UTF-8 file near 10 MB', () async {
    Diagnostics.add('large', {'sample': '中' * 3332000});
    Diagnostics.add('last.event');
    final bytes = diagnosticFileBytes();
    expect(bytes.length, inInclusiveRange(9996000, Diagnostics.maxExportBytes));
    MethodCall? received;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received = call;
      return true;
    });
    expect(await saveAndroidDiagnostics(bytes), isTrue);
    expect(received?.method, 'exportDiagnostics');
    final file = received!.arguments['bytes'] as Uint8List;
    expect(utf8.decode(file), endsWith('\n${Diagnostics.export()}\n'));
  });

  test('canceling the Android picker does not report success', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => false);
    expect(await saveAndroidDiagnostics(diagnosticFileBytes()), isFalse);
  });
}
