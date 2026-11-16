import 'dart:async';

import 'package:logging/logging.dart';

import '../gateway/gateway_host.dart';
import '../host/runtime_host.dart';
import '../logging/app_logger.dart';
import 'process_registry.dart';
import 'services/agent_server_service.dart';
import 'services/embedding_service.dart';
import 'services/harness_server_service.dart';
import 'services/llama_service.dart';
import 'services/opentool_daemon_service.dart';
import 'services/tts_service.dart';
import 'services/whisper_service.dart';

/// Service orchestrator
///
/// Implementation moved down from the original agentos_desktop DaemonManager:
/// uniformly manages the lifecycle of all background services.
class ServiceSupervisor {
  static final Logger _logger = AppLogger.daemonManager;
  static ServiceSupervisor? _instance;
  static ServiceSupervisor get instance => _instance ??= ServiceSupervisor._();

  ServiceSupervisor._();

  bool _initialized = false;

  /// Whether it has been initialized
  bool get isInitialized => _initialized;

  /// Agent Server instance (liteagent server)
  AgentServerService get agentServer => AgentServerService.instance;

  /// OpenTool Daemon instance
  OpentoolDaemonService get opentoolDaemon => OpentoolDaemonService.instance;

  /// Embedding service instance
  EmbeddingService get embeddingService => EmbeddingService.instance;

  /// API Gateway instance
  GatewayHost get gateway => GatewayHost.instance;

  /// Harness sidecar instance
  HarnessServerService get harnessServer => HarnessServerService.instance;

  /// LLM service instance
  LlamaService get llamaService => LlamaService.instance;

  /// Whisper service instance
  WhisperService get whisperService => WhisperService.instance;

  /// TTS service instance
  TtsService get ttsService => TtsService.instance;

  /// Initialize all daemon services
  ///
  /// Returns true when all succeed, and false when startup failed because the Gateway port is occupied.
  /// When [startEmbeddings] is false, embeddings is not started (can be turned off in the embedded low-resource profile).
  Future<bool> initialize({
    bool? startEmbeddings,
    bool startHarness = true,
    int? harnessPort,
    String? harnessNodeBin,
    String? harnessAdminApiUrl,
  }) async {
    if (_initialized) return true;

    final embeddingsEnabled =
        startEmbeddings ?? (RuntimeEnv.profile != RuntimeProfile.embedded);

    // 1. start the API Gateway
    final gatewayStarted = await gateway.start();
    if (!gatewayStarted) {
      final failure = gateway.lastStartFailure;
      if (failure?.kind == GatewayStartFailureKind.coreInitError) {
        _logger.severe('API Gateway 启动失败: 核心服务初始化错误: ${failure?.error}');
      } else {
        _logger.severe('API Gateway 启动失败: 端口 ${gateway.currentPort} 被占用且无法释放');
      }
      return false;
    }

    // Start services in dependency order
    // 2. start the Agent Server
    agentServer.startServer();
    // 3. start the OpenTool Daemon
    opentoolDaemon.startDaemon();

    // 4. start the host's single HarnessKit runtime. The process that declares HarnessKit
    // is routed to by the Gateway for the App; the App itself does not provide a Harness HTTP API.
    if (startHarness) {
      harnessServer
          .startServer(
            port: harnessPort,
            gatewayPort: gateway.currentPort,
            nodeBin: harnessNodeBin,
            agentosBearerToken: gateway.harnessAgentosToken,
            adminApiUrl: harnessAdminApiUrl,
          )
          .then((result) {
            if (!result.success) {
              _logger.warning('Harness 服务启动失败: ${result.error}');
            }
          })
          .catchError((Object error, StackTrace stack) {
            _logger.warning('Harness 服务启动失败', error, stack);
          });
    }

    // 5. start the Embedding service asynchronously (does not block the main program, since it starts slowly and is not a core dependency)
    if (embeddingsEnabled) {
      // ignore: unawaited_futures
      embeddingService.startService().then((result) {
        if (!result.success) {
          _logger.warning('Embedding 服务启动失败: ${result.error}');
        }
      });
    } else {
      _logger.info('按运行档位配置跳过 Embedding 服务启动');
    }

    _initialized = true;
    return true;
  }

  /// Stop all daemon services
  Future<void> shutdown() async {
    // Stop services in reverse order
    // 1. stop the Gateway first
    await gateway.stop();

    // 2. stop the LLM/Whisper/TTS services (these are local model services started by the user)
    await llamaService.stopAllServers();
    await whisperService.stopServer();
    await ttsService.stopServer();

    // 3. stop the backend services
    await embeddingService.stopService();
    await harnessServer.stopServer();
    await opentoolDaemon.stopDaemon();
    await agentServer.stopServer();

    _initialized = false;
  }

  /// Release resources
  Future<void> dispose() async {
    await gateway.dispose();
    embeddingService.dispose();
    await harnessServer.dispose();
    await opentoolDaemon.dispose();
    agentServer.dispose();
    llamaService.dispose();
    whisperService.dispose();
    ttsService.dispose();
    ProcessRegistry.instance.dispose();
  }
}
