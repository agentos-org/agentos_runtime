import 'model_repository.dart' show ModelTask;

/// Upper bound of the default maximum output tokens of a local chat model.
///
/// With a very large context (such as 128K) the proportionally computed value would be too large, and such a long single generation is both slow and rare,
/// so it is capped uniformly here; when a larger value is needed, write `max_output_tokens` explicitly in the built-in model configuration.
const int kLocalChatMaxOutputTokensCap = 32768;

/// With a small context (<= this value) the output takes at least half, otherwise too little room is left for the output.
const int _kSmallContextThreshold = 8192;

/// Derive the default maximum output tokens of a chat model from the context length.
///
/// The context window is shared by input and output, so the maximum output cannot equal the whole window and room must be left for the input:
/// - context <= 8192: take 1/2 (4096 -> 2048, 8192 -> 4096);
/// - context > 8192: take 1/4 for ordinary models (32768 -> 8192);
///   for reasoning (thinking) models the thinking process also counts as output, so take 1/2 (32768 -> 16384);
/// - the result does not exceed [kLocalChatMaxOutputTokensCap] and is at least 1.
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

/// Maximum output tokens that a local model exposes outward.
///
/// - non-chat tasks (embedding / asr / tts / decision) do not generate text, so null is returned
///   and the field is not output;
/// - chat tasks: [configured] (the built-in model configuration `max_output_tokens`, which can be changed by hand to the model's
///   official maximum generation length) acts as the upper bound, and the smaller of it and the default derived from the current context [contextSize]
///   (see [defaultChatMaxOutputTokens]) is taken. So reducing the context lowers it automatically,
///   while enlarging the context never exceeds the configured upper bound; when there is no [configured] (such as a manually imported model) the derived value
///   is used directly;
/// - when the context length is unknown only [configured] (possibly null) can be given.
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
