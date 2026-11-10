import 'model_repository.dart' show ModelTask;

/// 本地 chat 模型默认最大输出 token 数的上限。
///
/// 超大上下文（如 128K）下按比例算出的值会过大，单次生成这么长既慢又少见，
/// 这里统一封顶；需要更大值时在内置模型配置里显式写 `max_output_tokens`。
const int kLocalChatMaxOutputTokensCap = 32768;

/// 小上下文（<= 该值）时输出至少占一半，否则留给输出的空间过小。
const int _kSmallContextThreshold = 8192;

/// 按上下文长度推算 chat 模型的默认最大输出 token 数。
///
/// 上下文窗口由输入和输出共用，最大输出不能等于整个窗口，需要给输入留空间：
/// - 上下文 <= 8192：取 1/2（4096 -> 2048，8192 -> 4096）；
/// - 上下文 > 8192：普通模型取 1/4（32768 -> 8192）；
///   推理（带 thinking）模型的思考过程也算输出，取 1/2（32768 -> 16384）；
/// - 结果不超过 [kLocalChatMaxOutputTokensCap]，且至少为 1。
int defaultChatMaxOutputTokens(int contextSize, {bool reasoning = false}) {
  if (contextSize <= 1) return 1;
  final int value;
  if (contextSize <= _kSmallContextThreshold || reasoning) {
    value = contextSize ~/ 2;
  } else {
    value = contextSize ~/ 4;
  }
  return value.clamp(1, kLocalChatMaxOutputTokensCap);
}

/// 本地模型对外的最大输出 token 数。
///
/// - 非 chat 任务（embedding / asr / tts / decision）不生成文本，返回 null，
///   对外不输出该字段；
/// - chat 任务：[configured]（内置模型配置 `max_output_tokens`，可手工改成模型
///   官方的最大生成长度）作为上限，与按当前上下文 [contextSize] 推算出的默认值
///   （见 [defaultChatMaxOutputTokens]）取较小值。因此调小上下文会自动压低，
///   调大上下文也不会超过配置上限；没有 [configured]（如手动导入的模型）时直接
///   使用推算值；
/// - 上下文长度未知时只能给出 [configured]（可能为 null）。
int? localMaxOutputTokens({
  required ModelTask task,
  int? configured,
  int? contextSize,
  bool reasoning = false,
}) {
  if (task != ModelTask.chat) return null;
  if (contextSize == null) return configured;
  final byContext = defaultChatMaxOutputTokens(
    contextSize,
    reasoning: reasoning,
  );
  if (configured == null) return byContext;
  return configured < byContext ? configured : byContext;
}
