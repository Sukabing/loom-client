import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:loom/state/app_state.dart';
import 'package:loom/ui/composer.dart';

/// 回车发送的判定矩阵 + 开关持久化。
///
/// 这几条每一条都对应一个真实会踩的坑：默认开启会偷袭老用户、
/// 输入法选词时按 Enter 被当成发送、Shift+Enter 发出去而不是换行、
/// 发送中连按 Enter 重复提交。
void main() {
  group('回车发送判定', () {
    test('设置关闭（默认）：Enter 永远是换行', () {
      for (final text in ['你好', '', '   ']) {
        expect(
          decideComposerEnter(
            enterToSend: false,
            text: text,
            shiftPressed: false,
            composing: false,
            busy: false,
          ),
          ComposerEnterAction.newline,
        );
      }
    });

    test('设置开启 + 有内容 + 非组合态：发送', () {
      expect(
        decideComposerEnter(
          enterToSend: true,
          text: '在吗',
          shiftPressed: false,
          composing: false,
          busy: false,
        ),
        ComposerEnterAction.send,
      );
    });

    test('中文输入法组合/选词中的 Enter 不发送', () {
      expect(
        decideComposerEnter(
          enterToSend: true,
          text: 'nihao',
          shiftPressed: false,
          composing: true,
          busy: false,
        ),
        ComposerEnterAction.newline,
        reason: '这一下 Enter 属于输入法上屏，抢过来就会丢字',
      );
    });

    test('Shift+Enter 换行', () {
      expect(
        decideComposerEnter(
          enterToSend: true,
          text: '第一行',
          shiftPressed: true,
          composing: false,
          busy: false,
        ),
        ComposerEnterAction.newline,
      );
    });

    test('空消息 / 只有空白：不提交', () {
      for (final text in ['', '   ', '\n', '\t ']) {
        expect(
          decideComposerEnter(
            enterToSend: true,
            text: text,
            shiftPressed: false,
            composing: false,
            busy: false,
          ),
          ComposerEnterAction.newline,
        );
      }
    });

    test('发送中 / 上传中：不重复提交', () {
      expect(
        decideComposerEnter(
          enterToSend: true,
          text: '已经发了一条',
          shiftPressed: false,
          composing: false,
          busy: true,
        ),
        ComposerEnterAction.newline,
      );
    });
  });

  group('设置持久化', () {
    test('默认关闭；setEnterToSend 写盘，下次启动读回来', () async {
      SharedPreferences.setMockInitialValues({});
      final app = AppState();
      await app.debugReloadPreferences();
      expect(app.enterToSend, isFalse);

      await app.setEnterToSend(true);
      expect(app.enterToSend, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('enter_to_send'), isTrue);

      // 重新读一遍（模拟下次启动）
      final restarted = AppState();
      await restarted.debugReloadPreferences();
      expect(restarted.enterToSend, isTrue);
    });
  });
}
