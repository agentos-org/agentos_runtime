import 'dart:async';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart' show NotifyKitService;
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart' show LiteAgentSDK;
import 'package:logging/logging.dart';

import 'apps/app_catalog_provider.dart';
import 'gateway/gateway_host.dart';
import 'host/runtime_events.dart';
import 'host/runtime_host.dart';
import 'locator/runtime_service_locator.dart';
import 'logging/app_logger.dart';
import 'migration/migration_runner.dart';
import 'migration/migrations.dart';
import 'model/model_store.dart';
import 'runtime_config.dart';
import 'storage/hive_storage.dart';
import 'supervisor/process_registry.dart';
import 'supervisor/service_supervisor.dart';

/// AgentOS Runtime facade
///
/// The runtime core that agentos_desktop and agentos_embedding both depend on:
/// - data migration and storage initialization
/// - orphan process cleanup
/// - Kernel bootstrap and API Gateway hosting
/// - managed service orchestration (liteagent / opentool / embeddings / llama / whisper / tts)
/// - model business facade (ModelStore)
///
/// Typical usage (embedding):
/// ```dart
/// final runtime = await AgentOSRuntime.create(host: host, config: config);
/// await runtime.start();
/// final server = AdminServer(runtime: runtime, ...); // dependency injection
/// ```
class AgentOSRuntime {
  static final Logger _logger = AppLogger.bootstrap;

  AgentOSRuntime._({
    required this.host,
    required this.config,
    required this.appCatalog,
    required this.notifyKit,
  });

  /// Platform host
  final RuntimeHost host;

  /// Runtime configuration
  final RuntimeConfig config;

  /// App catalog (embedded uses EmptyAppCatalog, which naturally excludes third-party apps)
  final AppCatalogProvider appCatalog;

  /// Shared platform notification center used by Runtime, Apps and the Shell.
  final NotifyKitService notifyKit;

  final _eventsController = StreamController<RuntimeEvent>.broadcast();

  bool _started = false;
  bool _stopped = false;

  /// Runtime event stream (startup progress / port conflicts / errors)
  Stream<RuntimeEvent> get events => _eventsController.stream;

  /// Whether it has started
  bool get isStarted => _started;

  /// Create the runtime (binds the host, but does not start any service)
  static Future<AgentOSRuntime> create({
    required RuntimeHost host,
    RuntimeConfig config = const RuntimeConfig(),
    AppCatalogProvider appCatalog = const EmptyAppCatalog(),
    NotifyKitService? notifyKit,
  }) async {
    RuntimeEnv.bind(host, legacyDataDirs: config.legacyDataDirs);
    return AgentOSRuntime._(
      host: host,
      config: config,
      appCatalog: appCatalog,
      notifyKit: notifyKit ?? NotifyKitService(),
    );
  }

  // ===========================================================================
  // Capability surface
  // ===========================================================================

  /// Service orchestrator (start/stop/status of each managed service)
  ServiceSupervisor get services => ServiceSupervisor.instance;

  /// Gateway host
  GatewayHost get gateway => GatewayHost.instance;

  /// Service locator
  RuntimeServiceLocator get serviceLocator => gateway.serviceLocator;

  /// Kernel service (available after the Gateway starts)
  KernelService? get kernel => gateway.kernelService;

  /// Shared LiteAgentSDK instance (available after the Gateway starts)
  LiteAgentSDK? get liteAgentSdk => gateway.liteAgentSdk;

  /// Model business facade
  ModelStore get models => ModelStore.instance;

  // ===========================================================================
  // Lifecycle
  // ===========================================================================

  /// Startup sequence (corresponding to steps 1~5 of the desktop Bootstrap):
  /// migration -> process cleanup -> Gateway/Kernel initialization -> managed services -> (optional) model auto-run
  ///
  /// Returning false means the Gateway port is occupied and startup failed (a portConflict event is also thrown up).
  Future<bool> start() async {
    if (_started) return true;

    // 0. data migration (before all services; Hive initialization is completed internally)
    //    Whether or not the migration fully succeeds, services are started with the new root.
    if (config.runMigrations) {
      _emit(RuntimeEventType.bootProgress, '执行数据迁移');
      try {
        await _runMigrations();
      } catch (e, st) {
        _logger.warning('数据迁移未完全成功，仍以新根启动: ${host.dataDir}', e, st);
        await Directory(host.dataDir).create(recursive: true);
        if (!HiveStorage.isInitialized) {
          await HiveStorage.init(host.dataDir);
        }
      }
    } else {
      await HiveStorage.init(host.dataDir);
    }

    // 1. clean up leftover processes
    if (config.cleanupOrphanedProcesses) {
      _emit(RuntimeEventType.bootProgress, '清理残留进程');
      await _cleanupOrphanedProcesses();
    }

    // 2. initialize the Gateway (Kernel bootstrap starts along with it)
    _emit(RuntimeEventType.bootProgress, '初始化 API Gateway');
    gateway.initialize(
      port: config.gatewayPort,
      dataPath: host.dataDir,
      appCatalog: appCatalog,
      exposeLan: config.gatewayExposeLan,
      enableHarness: config.startHarness,
      harnessPort: config.harnessPort,
      appToolConsumerBundleIds: config.appToolConsumerBundleIds,
      notifyKitService: notifyKit,
    );

    // 3. start the daemon services (Gateway + backend services)
    _emit(RuntimeEventType.bootProgress, '启动守护服务');
    final ok = await services.initialize(
      startEmbeddings: config.startEmbeddings,
      startHarness: config.startHarness,
      harnessPort: config.harnessPort,
      harnessNodeBin: config.harnessNodeBin,
      harnessAdminApiUrl: config.harnessAdminApiUrl,
    );
    if (!ok) {
      final failure = gateway.lastStartFailure;
      if (failure?.kind == GatewayStartFailureKind.coreInitError) {
        _eventsController.add(
          RuntimeEvent(
            type: RuntimeEventType.fatalError,
            message: '核心服务初始化失败: ${failure?.error}',
          ),
        );
      } else {
        _eventsController.add(
          RuntimeEvent(
            type: RuntimeEventType.portConflict,
            message: 'Gateway 端口被占用: ${gateway.currentPort}',
            port: gateway.currentPort,
          ),
        );
      }
      return false;
    }

    // 4. load the remote model cache (for ServiceLocator / kernel sync)
    ModelStore.instance.reloadRemoteModelsFromStorage();

    // 5. model auto-run (optional; on desktop it is handled by ModelManagerController)
    if (config.autoRunModels) {
      _emit(RuntimeEventType.bootProgress, '执行模型自动运行');
      // ignore: unawaited_futures
      ModelStore.instance.performAutoRunOnStartup();
    }

    _started = true;
    _emit(RuntimeEventType.bootProgress, 'runtime 启动完成');
    return true;
  }

  /// Shut down the runtime (idempotent)
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _started = false;

    try {
      await services.shutdown();
      await services.dispose();
    } catch (e) {
      _logger.severe('关闭 runtime 时发生错误: $e');
    } finally {
      await HiveStorage.close();
      await _eventsController.close();
    }
  }

  /// Run the versioned data migrations
  ///
  /// The root-switch import (0.5.3) completes before Hive is opened; afterwards Hive is initialized on demand,
  /// and then the Hive-dependent versioned migrations and path rewrites run.
  ///
  /// When the root-switch import fails, it still continues with the new root; 0.5.3 is marked as completed.
  Future<void> _runMigrations() async {
    final runner = MigrationRunner(
      appSupportPath: host.dataDir,
      legacyDataDirs: config.legacyDataDirs,
      migrations: allMigrations,
    );
    final count = await runner.run(
      ensureHive: () => HiveStorage.init(host.dataDir),
    );
    if (count > 0) {
      _logger.info('版本迁移完成，共执行 $count 项');
    }
  }

  /// Clean up leftover processes
  Future<void> _cleanupOrphanedProcesses() async {
    try {
      await ProcessRegistry.instance.initialize();
      await ProcessRegistry.instance.cleanupOrphanedProcesses();
      await ProcessRegistry.instance.scanAndCleanupByProcessName();
    } catch (e) {
      _logger.warning('清理残留进程时发生错误: $e');
    }
  }

  void _emit(RuntimeEventType type, String message) {
    _logger.info('[runtime] $message');
    if (!_eventsController.isClosed) {
      _eventsController.add(RuntimeEvent(type: type, message: message));
    }
  }
}
