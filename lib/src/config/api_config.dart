import 'package:agentos_api/agentos_api.dart' as api show ApiConfig;

/// API configuration constants
///
/// Desktop extension configuration, extending the ApiConfig of agentos_api
class ApiConfig {
  ApiConfig._();

  /// Default port
  static const int defaultPort = 8888;

  /// Host name
  static const String host = api.ApiConfig.host;

  /// Internal service host (target of proxy forwarding)
  static const String internalHost = api.ApiConfig.internalHost;

  // ============ Kit paths ============

  /// LiteAgent agent service path
  static const String liteagentPath = api.ApiConfig.agentkitPath;

  /// OpenTool tool service path
  static const String opentoolPath = api.ApiConfig.toolkitPath;

  /// ModelKit path - unified entry of the model proxy classified by task
  ///
  /// Covers four kinds of tasks: chat (text + vision; VLM is marked by `capabilities.vision`), embedding,
  /// asr and tts.
  static const String modelkitPath = api.ApiConfig.modelkitPath;

  // ============ ModelKit sub-paths ============

  /// Chat service path (text + vision unified)
  ///
  /// VLM is marked by `capabilities.vision` and reuses the same endpoint.
  static const String modelChatPath = api.ApiConfig.modelChatPath;

  /// Text embedding service path
  static const String modelEmbeddingPath = api.ApiConfig.modelEmbeddingPath;

  /// Speech recognition (ASR / speech-to-text) service path
  static const String modelAsrPath = api.ApiConfig.modelAsrPath;

  /// Text-to-speech (TTS) service path
  static const String modelTtsPath = api.ApiConfig.modelTtsPath;

  /// Decision model (llama.cpp `/v1/systemone`) service path
  static const String modelDecisionPath = api.ApiConfig.modelDecisionPath;

  // ============ Embedding service ports ============

  /// Default port of the embedding service
  static const int defaultEmbeddingPort = 9537;

  /// Default port of the Harness sidecar
  static const int defaultHarnessPort = api.ApiConfig.defaultHarnessPort;

  /// Default port of the Chroma vector database
  static const int defaultChromaPort = 8000;

  // ============ Utility methods ============

  /// Get the API base URL
  ///
  /// Example: http://localhost:8888
  static String getBaseUrl([int? port]) =>
      api.ApiConfig.getBaseUrl(port ?? defaultPort);

  /// Get the full URL of the given service
  ///
  /// Example: http://localhost:8888/modelkit/chat
  static String getServiceUrl(String servicePath, [int? port]) =>
      '${getBaseUrl(port)}$servicePath';

  /// Get the internal service address (for proxy forwarding)
  ///
  /// Example: http://127.0.0.1:9527
  static String getInternalUrl(int port) => api.ApiConfig.getInternalUrl(port);

  // ============ Service identifiers ============

  /// Chat service identifier (text + vision, unified)
  static const String serviceLlmChat = api.ApiConfig.serviceLlmChat;

  static const String serviceLlmEmbedding = api.ApiConfig.serviceLlmEmbedding;
  static const String serviceLlmTts = api.ApiConfig.serviceLlmTts;
  static const String serviceLlmAsr = api.ApiConfig.serviceLlmAsr;
  static const String serviceLlmDecision = api.ApiConfig.serviceLlmDecision;

  // ============ Service display names (Chinese) ============

  static const String liteagentNameZh = api.ApiConfig.liteagentNameZh;
  static const String opentoolNameZh = api.ApiConfig.opentoolNameZh;

  /// Chinese name of the chat service (text + vision, unified)
  static const String llmChatNameZh = api.ApiConfig.llmChatNameZh;

  static const String llmEmbeddingNameZh = api.ApiConfig.llmEmbeddingNameZh;
  static const String llmTtsNameZh = api.ApiConfig.llmTtsNameZh;
  static const String llmAsrNameZh = api.ApiConfig.llmAsrNameZh;
  static const String llmDecisionNameZh = api.ApiConfig.llmDecisionNameZh;

  static String getDisplayNameZh(String serviceKey) =>
      api.ApiConfig.getDisplayNameZh(serviceKey);
}
