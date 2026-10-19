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

/// 服务编排器
///
/// 原 agentos_desktop 的 DaemonManager 下沉实现：
/// 统一管理所有后台服务的生命周期。
class ServiceSupervisor {
  static final Logger _logger = AppLogger.daemonManager;
  static ServiceSupervisor? _instance;
  static ServiceSupervisor get instance => _instance ??= ServiceSupervisor._();

  ServiceSupervisor._();

  bool _initialized = false;

  /// 是否已初始化
  bool get isInitialized => _initialized;

  /// Agent Server 实例（liteagent server）
  AgentServerService get agentServer => AgentServerService.instance;

  /// OpenTool Daemon 实例
  OpentoolDaemonService get opentoolDaemon => OpentoolDaemonService.instance;

  /// Embedding 服务实例
  EmbeddingService get embeddingService => EmbeddingService.instance;

  /// API Gateway 实例
  GatewayHost get gateway => GatewayHost.instance;

  /// Harness sidecar 实例
  HarnessServerService get harnessServer => HarnessServerService.instance;

  /// LLM 服务实例
  LlamaService get llamaService => LlamaService.instance;

  /// Whisper 服务实例
  WhisperService get whisperService => WhisperService.instance;

  /// TTS 服务实例
  TtsService get ttsService => TtsService.instance;

  /// 初始化所有守护服务
  ///
  /// 返回 true 表示全部成功，false 表示 Gateway 端口被占用启动失败。
  /// [startEmbeddings] 为 false 时不启动 embeddings（嵌入式低资源档位可关闭）。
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

    // 1. 启动 API Gateway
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

    // 按依赖顺序启动服务
    // 2. 启动 Agent Server
    agentServer.startServer();
    // 3. 启动 OpenTool Daemon
    opentoolDaemon.startDaemon();

    // 4. 启动宿主唯一的 HarnessKit runtime。声明 HarnessKit 的 process
    // App 由 Gateway 路由到该进程；App 本身不提供 Harness HTTP API。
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

    // 5. 异步启动 Embedding 服务（不阻塞主程序，因为它启动较慢且非核心依赖）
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

  /// 停止所有守护服务
  Future<void> shutdown() async {
    // 按相反顺序停止服务
    // 1. 先停止 Gateway
    await gateway.stop();

    // 2. 停止 LLM/Whisper/TTS 服务（这些是用户启动的本地模型服务）
    await llamaService.stopAllServers();
    await whisperService.stopServer();
    await ttsService.stopServer();

    // 3. 停止后端服务
    await embeddingService.stopService();
    await harnessServer.stopServer();
    await opentoolDaemon.stopDaemon();
    await agentServer.stopServer();

    _initialized = false;
  }

  /// 释放资源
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
