import 'package:agentos_api/agentos_api.dart' as api show ApiConfig;

/// API 配置常量
///
/// 桌面端扩展配置，继承 agentos_api 的 ApiConfig
class ApiConfig {
  ApiConfig._();

  /// 默认端口
  static const int defaultPort = 8888;

  /// 主机名
  static const String host = api.ApiConfig.host;

  /// 内部服务主机（用于代理转发目标）
  static const String internalHost = api.ApiConfig.internalHost;

  // ============ Kit 路径 ============

  /// LiteAgent 智能体服务路径
  static const String liteagentPath = api.ApiConfig.agentkitPath;

  /// OpenTool 工具服务路径
  static const String opentoolPath = api.ApiConfig.toolkitPath;

  /// ModelKit 路径 —— 按 task 分类的模型代理统一入口
  ///
  /// 涵盖 chat（文本 + 视觉，VLM 由 `capabilities.vision` 标识）、embedding、
  /// asr、tts 四类任务。
  static const String modelkitPath = api.ApiConfig.modelkitPath;

  // ============ ModelKit 子路径 ============

  /// 对话服务路径（文本 + 视觉统一）
  ///
  /// VLM 由 `capabilities.vision` 标识，复用同一端点。
  static const String modelChatPath = api.ApiConfig.modelChatPath;

  /// 文本嵌入服务路径
  static const String modelEmbeddingPath = api.ApiConfig.modelEmbeddingPath;

  /// 语音识别（ASR / speech-to-text）服务路径
  static const String modelAsrPath = api.ApiConfig.modelAsrPath;

  /// 文本转语音（TTS）服务路径
  static const String modelTtsPath = api.ApiConfig.modelTtsPath;

  /// 决策模型（llama.cpp `/v1/systemone`）服务路径
  static const String modelDecisionPath = api.ApiConfig.modelDecisionPath;

  // ============ Embedding 服务端口 ============

  /// Embedding 服务默认端口
  static const int defaultEmbeddingPort = 9537;

  /// Harness sidecar 默认端口
  static const int defaultHarnessPort = api.ApiConfig.defaultHarnessPort;

  /// Chroma 向量数据库默认端口
  static const int defaultChromaPort = 8000;

  // ============ 工具方法 ============

  /// 获取 API 基础 URL
  ///
  /// 示例: http://localhost:8888
  static String getBaseUrl([int? port]) =>
      api.ApiConfig.getBaseUrl(port ?? defaultPort);

  /// 获取指定服务的完整 URL
  ///
  /// 示例: http://localhost:8888/modelkit/chat
  static String getServiceUrl(String servicePath, [int? port]) =>
      '${getBaseUrl(port)}$servicePath';

  /// 获取内部服务地址（用于代理转发）
  ///
  /// 示例: http://127.0.0.1:9527
  static String getInternalUrl(int port) => api.ApiConfig.getInternalUrl(port);

  // ============ 服务标识符 ============

  /// 对话服务标识（文本 + 视觉，统一）
  static const String serviceLlmChat = api.ApiConfig.serviceLlmChat;

  static const String serviceLlmEmbedding = api.ApiConfig.serviceLlmEmbedding;
  static const String serviceLlmTts = api.ApiConfig.serviceLlmTts;
  static const String serviceLlmAsr = api.ApiConfig.serviceLlmAsr;
  static const String serviceLlmDecision = api.ApiConfig.serviceLlmDecision;

  // ============ 服务显示名称（中文）============

  static const String liteagentNameZh = api.ApiConfig.liteagentNameZh;
  static const String opentoolNameZh = api.ApiConfig.opentoolNameZh;

  /// 对话服务中文名（文本 + 视觉，统一）
  static const String llmChatNameZh = api.ApiConfig.llmChatNameZh;

  static const String llmEmbeddingNameZh = api.ApiConfig.llmEmbeddingNameZh;
  static const String llmTtsNameZh = api.ApiConfig.llmTtsNameZh;
  static const String llmAsrNameZh = api.ApiConfig.llmAsrNameZh;
  static const String llmDecisionNameZh = api.ApiConfig.llmDecisionNameZh;

  static String getDisplayNameZh(String serviceKey) =>
      api.ApiConfig.getDisplayNameZh(serviceKey);
}
