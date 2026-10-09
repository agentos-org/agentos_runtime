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

/// AgentOS Runtime 门面
///
/// agentos_desktop 与 agentos_embedding 共同依赖的运行时核心：
/// - 数据迁移与存储初始化
/// - 孤儿进程清理
/// - Kernel 引导与 API Gateway 托管
/// - 受管服务编排（liteagent / opentool / embeddings / llama / whisper / tts）
/// - 模型业务门面（ModelStore）
///
/// 典型用法（embedding）：
/// ```dart
/// final runtime = await AgentOSRuntime.create(host: host, config: config);
/// await runtime.start();
/// final server = AdminServer(runtime: runtime, ...); // 依赖注入
/// ```
class AgentOSRuntime {
  static final Logger _logger = AppLogger.bootstrap;

  AgentOSRuntime._({
    required this.host,
    required this.config,
    required this.appCatalog,
    required this.notifyKit,
  });

  /// 平台宿主
  final RuntimeHost host;

  /// 运行配置
  final RuntimeConfig config;

  /// 应用目录（嵌入式为 EmptyAppCatalog，天然排除第三方应用）
  final AppCatalogProvider appCatalog;

  /// Shared platform notification center used by Runtime, Apps and the Shell.
  final NotifyKitService notifyKit;

  final _eventsController = StreamController<RuntimeEvent>.broadcast();

  bool _started = false;
  bool _stopped = false;

  /// runtime 事件流（启动进度 / 端口冲突 / 错误）
  Stream<RuntimeEvent> get events => _eventsController.stream;

  /// 是否已启动
  bool get isStarted => _started;

  /// 创建 runtime（绑定宿主，但不启动任何服务）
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
  // 能力面
  // ===========================================================================

  /// 服务编排器（各受管服务启停 / 状态）
  ServiceSupervisor get services => ServiceSupervisor.instance;

  /// Gateway 宿主
  GatewayHost get gateway => GatewayHost.instance;

  /// 服务定位器
  RuntimeServiceLocator get serviceLocator => gateway.serviceLocator;

  /// 内核服务（Gateway 启动后可用）
  KernelService? get kernel => gateway.kernelService;

  /// 共享 LiteAgentSDK 实例（Gateway 启动后可用）
  LiteAgentSDK? get liteAgentSdk => gateway.liteAgentSdk;

  /// 模型业务门面
  ModelStore get models => ModelStore.instance;

  // ===========================================================================
  // 生命周期
  // ===========================================================================

  /// 启动序列（对应桌面 Bootstrap 的 1~5 步）：
  /// 迁移 → 进程清理 → Gateway/Kernel 初始化 → 受管服务 →（可选）模型自动运行
  ///
  /// 返回 false 表示 Gateway 端口被占用启动失败（同时上抛 portConflict 事件）。
  Future<bool> start() async {
    if (_started) return true;

    // 0. 数据迁移（在所有服务之前；内部完成 Hive 初始化）
    //    无论迁移是否完全成功，都以新根启动服务。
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

    // 1. 清理残留进程
    if (config.cleanupOrphanedProcesses) {
      _emit(RuntimeEventType.bootProgress, '清理残留进程');
      await _cleanupOrphanedProcesses();
    }

    // 2. 初始化 Gateway（Kernel 引导随之开始）
    _emit(RuntimeEventType.bootProgress, '初始化 API Gateway');
    gateway.initialize(
      port: config.gatewayPort,
      dataPath: host.dataDir,
      appCatalog: appCatalog,
      exposeLan: config.gatewayExposeLan,
      enableHarness: config.startHarness,
      harnessPort: config.harnessPort,
      notifyKitService: notifyKit,
    );

    // 3. 启动守护服务（Gateway + 后端服务）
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

    // 4. 加载远端模型缓存（供 ServiceLocator / kernel 同步使用）
    ModelStore.instance.reloadRemoteModelsFromStorage();

    // 5. 模型自动运行（可选；desktop 由 ModelManagerController 负责）
    if (config.autoRunModels) {
      _emit(RuntimeEventType.bootProgress, '执行模型自动运行');
      // ignore: unawaited_futures
      ModelStore.instance.performAutoRunOnStartup();
    }

    _started = true;
    _emit(RuntimeEventType.bootProgress, 'runtime 启动完成');
    return true;
  }

  /// 关闭 runtime（幂等）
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

  /// 执行版本数据迁移
  ///
  /// 换根导入（0.5.3）在 Hive 打开之前完成；其后按需初始化 Hive，
  /// 再执行依赖 Hive 的版本迁移与路径重写。
  ///
  /// 换根导入失败时仍以新根继续；0.5.3 会被标为已完成。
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

  /// 清理残留进程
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
