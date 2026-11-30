/// 输入框回车行为判定。
///
/// 单独抽成纯函数的原因：真正容易错的是几个边界 —— 中文输入法正在
/// 组合/选词时按 Enter 是"上屏"，不是"发送"；Shift+Enter 必须是换行；
/// 空消息和发送中不能重复提交。这些都在这里判定，控件里不做判断。
library;

enum ComposerEnterAction {
  /// 提交（走和发送按钮同一个方法）。
  send,

  /// 不拦截：交给输入框插入换行 / 交给输入法上屏。
  newline,
}

/// 决定一次 Enter 按下该做什么。
///
/// 返回 [ComposerEnterAction.newline] 时调用方必须把事件交还给框架，
/// 否则输入法组合状态下的 Enter 会被吞掉。
ComposerEnterAction decideComposerEnter({
  required bool enterToSend,
  required String text,
  required bool shiftPressed,
  required bool composing,
  required bool busy,
}) {
  // 设置关着：保持原来的回车换行。
  if (!enterToSend) return ComposerEnterAction.newline;
  // 输入法正在组合/选词：这一下 Enter 属于输入法。
  if (composing) return ComposerEnterAction.newline;
  // Shift+Enter 明确是换行。
  if (shiftPressed) return ComposerEnterAction.newline;
  // 没有内容、或者正在上传/发送：不提交，也不吞键。
  if (busy) return ComposerEnterAction.newline;
  if (text.trim().isEmpty) return ComposerEnterAction.newline;
  return ComposerEnterAction.send;
}
