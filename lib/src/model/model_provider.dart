import '../i18n/runtime_i18n.dart';

/// 本地模型 provider 规范化工具
///
/// 全应用统一的"模型提供方"取值集合。无论模型来源是系统内置、agentos 远端、
/// 用户自定义远端还是用户本地导入，写入本地模型对象时都必须落在以下集合内：
///
///   [openai, openaiCompatible, deepseek, glm, kimi, mimo, minimax, qwen]
///
/// 其中 [openaiCompatible]（OpenAI Compatible）表示"任意 OpenAI 协议兼容端点"，
/// 是内置模型 / agentos 远端模型 / 用户自定义模型在无法匹配到具体厂商时的默认值。
///
/// 该集合（除 [openaiCompatible] 外）同时充当 liteagent `lite_oneapi` 的上游 adapter
/// 取值：agentos-api / agentos-kernel 在用 liteagent 发请求时会自动设置
/// `provider = lite_oneapi`、`adapter = <model.provider>`。由于 `lite_oneapi`
/// 没有独立的 `openai_compatible` adapter（其 `openai` adapter 本身即通用
/// /v1/chat/completions），下发请求时需通过 [adapter] 把 [openaiCompatible]
/// 折叠回 [openai]。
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

  /// 规范化后的全部取值（UI 下拉、校验均以此为准）。
  ///
  /// [openaiCompatible] 排在最后（UI 列表末尾），但仍作为各转换场景的默认值。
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

  /// 界面显示用的"科学大小写"名称
  ///
  /// 仅 [openaiCompatible] 需要随语言切换（中文 `OpenAI兼容` / 英文 `OpenAI Compatible`），
  /// 其余均为品牌名，不做国际化。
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

  /// 把任意来源的 provider 字符串映射到规范集合；无法匹配时返回 [fallback]
  /// （默认 [openai]，内置 / agentos 远端等"转换为本地存储"的场景会传入
  /// [openaiCompatible]）。
  ///
  /// 匹配时忽略大小写并剔除非字母数字字符（如 `z.ai` → `zai`），同时兼容常见
  /// 品牌/厂商别名（如 `alibaba`/`tongyi` → `qwen`，`moonshot` → `kimi`）。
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

  /// 把 provider 映射为 `lite_oneapi` 识别的上游 adapter 名称。
  ///
  /// `lite_oneapi` 仅识别 [openai, deepseek, glm, kimi, mimo, minimax, qwen]；
  /// [openaiCompatible] 没有独立 adapter，统一折叠到 [openai]（通用
  /// /v1/chat/completions）。其余取值经 [normalize] 后原样返回。
  static String adapter(String? provider) {
    final p = normalize(provider);
    return p == openaiCompatible ? openai : p;
  }
}
