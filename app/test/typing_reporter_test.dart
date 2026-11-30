import 'package:flutter_test/flutter_test.dart';

import 'package:loom/core/typing_reporter.dart';

/// 记录每一次上报，并且能模拟"发送时抛异常"（socket 断了）。
class _Recorder {
  final List<(String, bool, int)> reports = [];
  bool throwOnSend = false;

  void send(String cid, bool typing, int ttlMs) {
    if (throwOnSend) throw StateError('socket gone');
    reports.add((cid, typing, ttlMs));
  }

  List<bool> get flags => [for (final report in reports) report.$2];
  int get trueCount => flags.where((flag) => flag).length;
  int get falseCount => flags.where((flag) => !flag).length;
}

void main() {
  late DateTime now;
  late _Recorder recorder;
  late TypingReporter reporter;

  setUp(() {
    now = DateTime.utc(2026, 11, 20, 12);
    recorder = _Recorder();
    reporter = TypingReporter(send: recorder.send, now: () => now);
  });

  void advance(int milliseconds) =>
      now = now.add(Duration(milliseconds: milliseconds));

  test('首次聚焦就上报 true，空输入框也算', () {
    reporter.bind('c1');
    reporter.focusGained();

    expect(recorder.reports, [('c1', true, 8000)]);
    expect(reporter.isTyping, isTrue);
  });

  test('2 秒内连续编辑不重复发（每键一发就是轰炸）', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(300);

    for (var i = 0; i < 5; i++) {
      reporter.onEdit();
      advance(200);
    }

    expect(recorder.trueCount, 1);
    expect(recorder.reports, [('c1', true, 8000)]);
  });

  test('超过 2 秒再次编辑会续期，边界正好 2 秒也放行', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(2100);
    reporter.onEdit();
    expect(recorder.trueCount, 2);

    // 1.999 秒：还不到续期间隔，跳过
    advance(1999);
    reporter.onEdit();
    expect(recorder.trueCount, 2);

    // 再 1ms 正好凑满 2 秒：放行
    advance(1);
    reporter.onEdit();
    expect(recorder.trueCount, 3);
    expect(recorder.falseCount, 0);
  });

  test('失焦上报 false，重复失焦不重复发，再聚焦重新 true', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(1000);

    reporter.focusLost();
    expect(recorder.flags, [true, false]);

    reporter.focusLost();
    expect(recorder.flags, [true, false]);

    reporter.focusGained();
    expect(recorder.flags, [true, false, true]);
  });

  test('发送一段消息后仍聚焦：保持 true，不会因为按发送键变 false', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(2500);
    reporter.onEdit(); // 续期

    // 发送 = 清空输入框，焦点还在。状态机这边没有 false 事件，
    // 所以对面看到的仍然是「正在输入」。
    expect(recorder.flags, [true, true]);
    expect(reporter.isTyping, isTrue);
    expect(recorder.falseCount, 0);
  });

  test('租约 8 秒自然到期后不再上报 true，再编辑才重新进入', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(7999);

    // 租约还在，但期间什么都没发（没有 Timer，全靠懒判定）
    expect(reporter.isTyping, isTrue);
    expect(recorder.reports.length, 1);

    advance(2);
    expect(reporter.isTyping, isFalse);
    // 到期也不补发 false：服务端按 ttl_ms 自己熄灯
    expect(recorder.reports.length, 1);

    reporter.onEdit(); // 仍聚焦 + 用户又动了键盘
    expect(recorder.trueCount, 2);
    expect(reporter.isTyping, isTrue);
  });

  test('退到后台上报 false，回前台仍聚焦则重新 true', () {
    reporter.bind('c1');
    reporter.focusGained();
    advance(1000);

    reporter.suspend();
    expect(recorder.flags, [true, false]);

    advance(1000);
    reporter.resume();
    expect(recorder.flags, [true, false, true]);
  });

  test('没聚焦时后台切换 / 回前台都不发（状态没变就别打扰服务端）', () {
    reporter.bind('c1');
    reporter.suspend();
    reporter.resume();
    expect(recorder.reports, isEmpty);
  });

  test('发送函数抛错不影响后续续期，也不往外冒异常', () {
    reporter.bind('c1');
    recorder.throwOnSend = true;

    expect(reporter.focusGained, returnsNormally);
    expect(recorder.reports, isEmpty);

    advance(2000);
    recorder.throwOnSend = false;
    reporter.onEdit(); // 下一次续期自己补上
    expect(recorder.trueCount, 1);

    advance(2000);
    reporter.onEdit();
    expect(recorder.trueCount, 2);

    recorder.throwOnSend = true;
    expect(reporter.focusLost, returnsNormally);
    recorder.throwOnSend = false;
    reporter.focusGained();
    expect(recorder.flags, [true, true, true]);
  });

  test('切换会话先给旧会话补一条 false，再换绑', () {
    reporter.bind('c1');
    reporter.focusGained();

    reporter.bind('c2');
    expect(recorder.reports, [
      ('c1', true, 8000),
      ('c1', false, 8000),
    ]);
    expect(reporter.cid, 'c2');
    expect(reporter.isTyping, isFalse);
  });

  test('stop 幂等：离开页面补 false，之后 dispose 不再重复发', () {
    reporter.bind('c1');
    reporter.focusGained();
    reporter.focusLost();
    reporter.stop();
    reporter.stop();

    expect(recorder.flags, [true, false]);
    expect(reporter.cid, isNull);
  });

  test('非法会话不发送（空的 / 带空白的 / 超长的 / null）', () {
    for (final cid in ['', ' c1', 'c 1', 'c1\n', 'x' * 129, null]) {
      final target = TypingReporter(send: recorder.send, now: () => now);
      target.bind(cid);
      target.focusGained();
      target.onEdit();
      target.focusLost();
      target.stop();
      expect(target.cid, isNull, reason: 'cid=$cid');
    }
    expect(recorder.reports, isEmpty);
    expect(isTypingTargetValid('c1'), isTrue);
  });

  test('租约毫秒数跟着 ttl 走，不是写死的 8000', () {
    final short = TypingReporter(
      send: recorder.send,
      now: () => now,
      ttl: const Duration(seconds: 4),
    )..bind('c1');
    short.focusGained();
    expect(recorder.reports.single.$3, 4000);
  });
}
