import '../i18n/runtime_i18n.dart';

/// Normalization utilities for local model providers
///
/// The set of "model provider" values unified across the whole app. Whether the model comes from the system built-ins, agentos remote,
/// user-defined remote or user-imported local, the value written to a local model object must fall within this set:
///
///   [openai, openaiCompatible, deepseek, glm, kimi, mimo, minimax, qwen]
///
/// Among them [openaiCompatible] (OpenAI Compatible) means "any OpenAI-protocol-compatible endpoint",
/// and is the default value for built-in models / agentos remote models / user-defined models when no specific vendor can be matched.
///
/// This set (other than [openaiCompatible]) also serves as the values of the upstream adapter of liteagent `lite_oneapi`:
/// when agentos-api / agentos-kernel send requests with liteagent, they automatically set
/// `provider = lite_oneapi` and `adapter = <model.provider>`. Since `lite_oneapi`
/// has no standalone `openai_compatible` adapter (its `openai` adapter is itself the generic
/// /v1/chat/completions), when sending the request [openaiCompatible] needs to be folded
/// back to [openai] through [adapter].
class ModelProvider {
  ModelProvider._();

  static const String openai = 'openai';
  static const String openaiCompatible = 'openai_compatible';
  static const String deepseek = 'deepseek';
  static const String glm = 'glm';
  static const String kimi = 'kimi';
  static const String mimo = 'mimo';
  static const String minimax = 'minimax';
  static const String qwen = 'qwen';

  /// All normalized values (the UI dropdown and validation are based on this).
  ///
  /// [openaiCompatible] comes last (at the end of the UI list), but is still the default value of each conversion scenario.
  static const List<String> all = [
    openai,
    deepseek,
    glm,
    kimi,
    mimo,
    minimax,
    qwen,
    openaiCompatible,
  ];

  /// Display names in "proper capitalization" for the UI
  ///
  /// Only [openaiCompatible] needs to follow the language switch (a localized name in Chinese / `OpenAI Compatible` in English),
  /// and the rest are brand names that are not internationalized.
  static String displayName(String provider) {
    switch (normalize(provider)) {
      case openaiCompatible:
        return 'providerOpenaiCompatible'.tr;
      case deepseek:
        return 'DeepSeek';
      case glm:
        return 'GLM';
      case kimi:
        return 'Kimi';
      case mimo:
        return 'MiMo';
      case minimax:
        return 'MiniMax';
      case qwen:
        return 'Qwen';
      case openai:
      default:
        return 'OpenAI';
    }
  }

  /// Map a provider string from any source to the canonical set; returns [fallback] when nothing matches
  /// (default [openai]; scenarios that "convert to local storage", such as built-in / agentos remote models, pass
  /// [openaiCompatible]).
  ///
  /// Matching ignores case and strips non-alphanumeric characters (such as `z.ai` -> `zai`), and is also compatible with common
  /// brand/vendor aliases (such as `alibaba`/`tongyi` -> `qwen`, `moonshot` -> `kimi`).
  static String normalize(String? raw, {String fallback = openai}) {
    if (raw == null) return fallback;
    final key = raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (key.isEmpty) return fallback;

    switch (key) {
      case 'openai':
      case 'gpt':
      case 'azureopenai':
        return openai;
      case 'openaicompatible':
        return openaiCompatible;
      case 'deepseek':
        return deepseek;
      case 'glm':
      case 'zhipu':
      case 'zhipuai':
      case 'chatglm':
      case 'zai':
        return glm;
      case 'kimi':
      case 'moonshot':
        return kimi;
      case 'mimo':
      case 'xiaomi':
        return mimo;
      case 'minimax':
      case 'abab':
        return minimax;
      case 'qwen':
      case 'qwq':
      case 'qvq':
      case 'alibaba':
      case 'tongyi':
      case 'dashscope':
        return qwen;
      default:
        return fallback;
    }
  }

  /// Map a provider to the upstream adapter name recognized by `lite_oneapi`.
  ///
  /// `lite_oneapi` only recognizes [openai, deepseek, glm, kimi, mimo, minimax, qwen];
  /// [openaiCompatible] has no standalone adapter and is folded uniformly into [openai] (generic
  /// /v1/chat/completions). Other values are returned unchanged after [normalize].
  static String adapter(String? provider) {
    final p = normalize(provider);
    return p == openaiCompatible ? openai : p;
  }
}
