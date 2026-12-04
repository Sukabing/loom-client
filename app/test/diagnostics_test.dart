import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loom/core/control_diagnostics.dart';
import 'package:loom/core/diagnostics.dart';

void main() {
  setUp(Diagnostics.clear);
  tearDown(Diagnostics.clear);

  test(
    'resets the log by UTF-8 size and rejects oversized individual entries',
    () {
      Diagnostics.add('expired.event');
      Diagnostics.add('large', {'sample': List.filled(3300000, '中').join()});
      Diagnostics.add('new.event', {'sample': List.filled(100000, '中').join()});
      var log = Diagnostics.export();
      expect(log, contains('log.reset'));
      expect(log, contains('new.event'));
      expect(log, isNot(contains('expired.event')));
      expect(utf8.encode(log).length, lessThan(Diagnostics.maxExportBytes));

      Diagnostics.add('too_large', {
        'sample': List.filled(3400000, '中').join(),
      });
      log = Diagnostics.export();
      expect(log, contains('size_limit'));
      expect(log, isNot(contains('too_large')));
    },
  );

  testWidgets('records controls without their labels or input values', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'secret-input-value');
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ControlDiagnostics(
          child: Scaffold(
            body: Column(
              children: [
                TextButton(
                  onPressed: () {},
                  child: const Text('private-label'),
                ),
                TextField(controller: controller),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('private-label'));
    await tester.pump();
    ControlDiagnostics.captureCurrent?.call();
    final log = Diagnostics.export();
    expect(log, contains('ui.controls'));
    expect(log, contains('ui.pointer'));
    expect(log, contains('isTextField'));
    expect(log, contains('tap'));
    expect(log, isNot(contains('secret-input-value')));
    expect(log, isNot(contains('private-label')));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
