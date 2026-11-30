import 'dart:collection';
import 'dart:convert';

class Diagnostics {
  static final _events = Queue<Map<String, Object?>>();

  // Callers supply only control-plane metadata. Never attach request bodies,
  // authentication headers, message IDs, or arbitrary exception strings.
  static void add(String event, [Map<String, Object?> fields = const {}]) {
    if (_events.length == 256) _events.removeFirst();
    _events.add({'time': DateTime.now().toUtc().toIso8601String(), 'event': event, ...fields});
  }

  static String export() => _events.map(jsonEncode).join('\n');
}
