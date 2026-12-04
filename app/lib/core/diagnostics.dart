import 'dart:collection';
import 'dart:convert';

class Diagnostics {
  static const maxExportBytes = 10000000;
  static const _bufferLimit = maxExportBytes - 1024;
  static final _events = Queue<String>();
  static int _bytes = 0;

  // Callers supply only control-plane metadata. Never attach request bodies,
  // authentication headers, message IDs, or arbitrary exception strings.
  static void add(String event, [Map<String, Object?> fields = const {}]) {
    final line = jsonEncode({
      'time': DateTime.now().toUtc().toIso8601String(),
      'event': event,
      ...fields,
    });
    final size = utf8.encode(line).length + 1;
    if (_bytes + size > _bufferLimit) {
      clear();
      add('log.reset', {'reason': 'size_limit'});
    }
    if (_bytes + size > _bufferLimit) return;
    _events.add(line);
    _bytes += size;
  }

  static void clear() {
    _events.clear();
    _bytes = 0;
  }

  static String export() => _events.join('\n');
}
