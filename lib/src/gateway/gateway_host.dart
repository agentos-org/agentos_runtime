import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart';
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';

import '../apps/app_catalog_provider.dart';
import '../locator/runtime_service_locator.dart';
import '../logging/app_logger.dart';
import '../model/model_store.dart';
import '../supervisor/services/harness_server_service.dart';
import 'kernel_service_sync_coordinator.dart';
import 'gateway_appkit_lifecycle.dart';

/// Gateway server state
enum GatewayServerState { stopped, starting, running, error }

/// Gateway server state information
class GatewayServerStatus {
  final GatewayServerState state;
  final String message;
  final int? port;

  const GatewayServerStatus({
    required this.state,
    required this.message,
    this.port,
  });
}

/// Reason why the Gateway failed to start
enum GatewayStartFailureKind {
  /// The port is occupied by another program and cannot be released
  portInUse,

  /// Core service initialization error (e.g. the SQLite native library failed to load, the data directory is not writable, etc.)
  coreInitError,
}

/// Details of the Gateway startup failure
class GatewayStartFailure {
  final GatewayStartFailureKind kind;
  final Object? error;

  const GatewayStartFailure(this.kind, [this.error]);

  @override
  String toString() =>
      'GatewayStartFailure(${kind.name}'
      '${error != null ? ", $error" : ""})';
}

/// AgentOS API Gateway host
///
/// Implementation moved down from AgentOSGatewayService of the former agentos_desktop:
/// - unified HTTP server management (in-process shelf server)
/// - KernelBootstrap bootstrapping and runtime configuration
/// - syncing service status / app list / remote model changes to the kernel
///
/// Differences from the desktop version:
/// - the app list comes from [AppCatalogProvider] (no longer directly depends on the Bundled/Installed services)
/// - a port conflict no longer pops up UI; it only returns false outward and the host decides how to notify
class GatewayHost {
  static final Logger _logger = AppLogger.gateway;

  GatewayHost._();

  static GatewayHost? _instance;

  /// Get the singleton instance
  static GatewayHost get instance => _instance ??= GatewayHost._();

  /// HTTP server
  HttpServer? _server;

  /// AuthKit service reference (available after start)
  AuthKitService? _authKitService;

  /// App authorization delivery bridge (available after start)
  AuthKitBridge? _authKitBridge;

  /// Shared NotifyKit center. Available after [initialize].
  NotifyKitService? _notifyKitService;

  /// Shared AppKit service. Lets the shell push events (for example
  /// `notification.activated`) to Apps. Available after the gateway started.
  final _appKitLifecycle = GatewayAppKitLifecycle();
  AppKitService? _previousAppKitService;
  Set<String> _appToolConsumerBundleIds = const {};

  /// Service locator
  late final RuntimeServiceLocator _serviceLocator;
  late final Future<KernelBootstrapResult> _bootstrapFuture;

  /// Kernel bootstrap result (available after start())
  KernelBootstrapResult? _bootstrapResult;

  /// Current port
  int _port = ApiConfig.defaultPort;

  /// Listening address (all interfaces by default; the host may switch to loopback during initialize)
  InternetAddress _bindAddress = InternetAddress.anyIPv4;

  bool _isInitialized = false;
  bool _isRunning = false;

  /// Reason of the most recent start() failure (readable after start() returns false)
  GatewayStartFailure? lastStartFailure;

  final _statusController = StreamController<GatewayServerStatus>.broadcast();

  /// App list change subscription
  StreamSubscription? _appCatalogSub;

  /// Remote model change subscription
  StreamSubscription? _remoteModelsSub;

  /// Unified service status change subscription
  StreamSubscription? _serviceStatusSub;

  /// Coordinator that syncs the Kernel service configuration (created on each Gateway start, closed on stop)
  KernelServiceSyncCoordinator? _kernelServiceSyncCoordinator;

  /// Whether it has been initialized
  bool get isInitialized => _isInitialized;

  /// Whether it is running
  bool get isRunning => _isRunning;

  /// Current port
  int get currentPort => _port;

  /// API base address
  String get baseUrl => ApiConfig.getBaseUrl(_port);

  /// Service status stream
  Stream<GatewayServerStatus> get statusStream => _statusController.stream;

  /// AuthKit session service (available after start)
  AuthKitService? get authKitService => _authKitService;

  /// AuthKit authorization delivery bridge (available after the Gateway starts).
  ///
  /// The host must call [AuthKitBridge.registerHandler] once the UI is ready,
  /// otherwise SDK deliveries get `desktop_not_ready`.
  AuthKitBridge? get authKitBridge => _authKitBridge;

  NotifyKitService? get notifyKitService => _notifyKitService;

  AppKitService? get appKitService => _appKitLifecycle.service;

  /// Registers an explicit client override for custom Gateway hosts.
  void registerHarnessKitClient({
    required String bundleId,
    required HarnessKitClient client,
  }) {
    if (_enableHarness && bundleId.trim() == defaultHarnessKitBundleId) {
      throw StateError(
        'The built-in Harness bundle is already served by its managed sidecar',
      );
    }
    _harnessKitClientRegistry.register(bundleId, client);
  }

  /// Unregisters one runtime override. The caller owns closing the client and
  /// stopping its runtime.
  HarnessKitClient? unregisterHarnessKitClient(String bundleId) =>
      _harnessKitClientRegistry.unregister(bundleId);

  /// Kernel data storage root (absolute path)
  String? _dataPath;

  /// App catalog provider
  AppCatalogProvider _appCatalog = const EmptyAppCatalog();

  /// Whether to start and mount the host's single HarnessKit sidecar.
  bool _enableHarness = false;
  int _harnessPort = ApiConfig.defaultHarnessPort;
  HarnessKitClient? _managedHarnessKitClient;
  final HarnessKitClientRegistry _harnessKitClientRegistry =
      HarnessKitClientRegistry();

  /// Initialize the gateway service
  ///
  /// Configures the service locator and port, but does not start the server.
  /// [dataPath] specifies the absolute storage directory of Kernel Hive/SQLite,
  /// avoiding Gateway startup failures in Release mode caused by a non-writable CWD.
  /// [appCatalog] app catalog provider (desktop injects third-party apps, embedding leaves it empty).
  /// [exposeLan] whether to open to the LAN (when false it only listens on 127.0.0.1).
  /// [enableHarness] whether to start and mount the built-in HarnessKit runtime.
  /// [harnessPort] loopback port of the built-in HarnessKit sidecar.
  /// Installed apps that declare HarnessKit only register a caller identity and reuse the same sidecar.
  void initialize({
    int? port,
    String? dataPath,
    AppCatalogProvider? appCatalog,
    bool exposeLan = true,
    bool enableHarness = true,
    int? harnessPort,
    Set<String> appToolConsumerBundleIds = const {},
    NotifyKitService? notifyKitService,
  }) {
    if (_isInitialized) {
      return;
    }

    if (enableHarness &&
        _harnessKitClientRegistry.resolve(defaultHarnessKitBundleId) != null) {
      throw StateError(
        'The built-in Harness bundle already has a registered sidecar',
      );
    }

    _appCatalog = appCatalog ?? const EmptyAppCatalog();
    _serviceLocator = RuntimeServiceLocator(appCatalog: _appCatalog);
    ModelStore.instance.watchAppModelSubscriptions(null);
    _port = port ?? ApiConfig.defaultPort;
    _dataPath = dataPath;
    _enableHarness = enableHarness;
    _harnessPort = harnessPort ?? ApiConfig.defaultHarnessPort;
    _notifyKitService = notifyKitService ?? NotifyKitService();
    _appToolConsumerBundleIds = Set.unmodifiable(appToolConsumerBundleIds);
    _previousAppKitService = null;
    _bindAddress = exposeLan
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;

    final runtimeConfig = _buildRuntimeConfig();
    _bootstrapFuture = KernelBootstrap.createKernel(
      _serviceLocator,
      runtime: runtimeConfig,
      gatewayPort: _port,
    );
    _isInitialized = true;
    _logger.info('网关服务初始化完成 (dataPath: ${_dataPath ?? "default"})');
  }

  /// Build the Kernel runtime configuration, using absolute paths
  KernelRuntimeConfig _buildRuntimeConfig() {
    final basePath = _dataPath;
    if (basePath == null) {
      return const KernelRuntimeConfig();
    }
    final dbRoot = '$basePath/.hive';
    return KernelRuntimeConfig(
      memoryDbPath: '$dbRoot/kernel_memory.sqlite',
      preferenceDbPath: '$dbRoot/kernel_preference.sqlite',
      modelProfilerDbPath: '$dbRoot/kernel_model_profiles.sqlite',
      cronDbPath: '$dbRoot/kernel_cron.sqlite',
    );
  }

  /// Start the gateway server
  Future<bool> start() async {
    _ensureInitialized();

    if (_isRunning) {
      return true;
    }

    lastStartFailure = null;

    _statusController.add(
      const GatewayServerStatus(
        state: GatewayServerState.starting,
        message: 'starting API Gateway...',
      ),
    );

    try {
      // Free occupied ports before starting (handles an old instance hiding in the background)
      await _killProcessUsingPort(_port);
      await Future.delayed(const Duration(milliseconds: 300));

      // Check whether the port is available (with a second retry)
      final portAvailable = await _checkPortAvailable(_port);
      if (!portAvailable) {
        lastStartFailure = const GatewayStartFailure(
          GatewayStartFailureKind.portInUse,
        );
        _statusController.add(
          GatewayServerStatus(
            state: GatewayServerState.error,
            message: 'port $_port already in use',
          ),
        );
        return false;
      }

      final bootstrapResult = await _bootstrapFuture;
      _bootstrapResult = bootstrapResult;
      final kernelFuture = Future.value(bootstrapResult.kernelService);
      final liteAgentSdk = bootstrapResult.liteAgentSdk;
      final harnessKitClient = _enableHarness
          ? (_managedHarnessKitClient ??= HarnessKitClient(
              baseUri: Uri.parse(ApiConfig.getInternalUrl(_harnessPort)),
              internalBearerToken:
                  HarnessServerService.instance.internalBearerToken,
            ))
          : null;

      // Create the request handler
      final appKitService =
          _previousAppKitService?.nextGeneration(
            appToolConsumerBundleIds: _appToolConsumerBundleIds,
          ) ??
          AppKitService(appToolConsumerBundleIds: _appToolConsumerBundleIds);
      final handler = createGatewayHandler(
        serviceLocator: _serviceLocator,
        kernelFuture: kernelFuture,
        liteAgentSdk: liteAgentSdk,
        enableLogging: true,
        enableCors: true,
        gatewayPort: _port,
        modelJobDirectory: _dataPath == null ? null : '$_dataPath/modelkit',
        harnessKitClient: harnessKitClient,
        harnessKitClientRegistry: _harnessKitClientRegistry,
        appKitServiceOverride: appKitService,
        onAuthKitReady: (service) {
          _authKitService = service;
        },
        onAuthKitBridgeReady: (bridge) {
          _authKitBridge = bridge;
        },
        notifyKitService: _notifyKitService,
        onNotifyKitReady: (service) {
          _notifyKitService = service;
        },
        onAppKitReady: (service) {
          _appKitLifecycle.replace(service);
          ModelStore.instance.watchAppModelSubscriptions(service);
        },
      );

      // Start the server
      _server = await shelf_io.serve(handler, _bindAddress, _port);

      _isRunning = true;

      _kernelServiceSyncCoordinator = KernelServiceSyncCoordinator(
        sync: () =>
            bootstrapResult.syncServicesFromServiceLocator(_serviceLocator),
        onInfo: _logger.info,
        onError: (message, error, stackTrace) {
          _logger.warning('$message: $error', error, stackTrace);
        },
      );

      // Subscribe to app list changes and update the kernel in real time
      _subscribeAppChanges(bootstrapResult);
      _logger.info('Gateway start: app change subscriptions installed');

      // Subscribe to remote model changes (ModelStore) and sync the model configuration to the kernel
      _subscribeRemoteModelChanges();

      // Subscribe to external service status changes and sync the configuration to the kernel dynamically
      _subscribeServiceStatusChanges(bootstrapResult);
      _logger.info('Gateway start: service status subscription installed');

      await syncServicesToKernelAndWait(source: '启动初始化');

      try {
        await _syncAppPresetsToKernel(bootstrapResult, source: '启动初始化');
        _logger.info('Gateway start: app presets sync completed');
      } catch (e) {
        _logger.warning(
          'Gateway start: initial app presets sync failed, continuing startup: $e',
        );
      }

      _statusController.add(
        GatewayServerStatus(
          state: GatewayServerState.running,
          message: 'API Gateway started',
          port: _port,
        ),
      );

      _logger.info('API Gateway 已启动，端口: $_port');
      return true;
    } catch (e) {
      // A failure can occur after the handler or socket was created. Release
      // the same resources as a normal stop before allowing another start.
      try {
        await stop();
      } on Object catch (cleanupError) {
        _logger.warning('Gateway startup cleanup failed: $cleanupError');
      }
      // The port check has passed, so an exception here is a core service initialization failure
      // (such as the SQLite native library failing to load, a non-writable data directory, a shelf binding error, etc.),
      // and must not be misreported by upper layers as "port occupied".
      lastStartFailure = GatewayStartFailure(
        GatewayStartFailureKind.coreInitError,
        e,
      );
      _statusController.add(
        GatewayServerStatus(
          state: GatewayServerState.error,
          message: 'start failed: $e',
        ),
      );
      _logger.severe('API Gateway 启动失败（核心服务初始化错误）: $e');
      return false;
    }
  }

  /// Stop the gateway server
  Future<void> stop() async {
    // AppKit hijacks SSE sockets, so closing HttpServer alone cannot close
    // them. Retire this gateway's subscriptions before dropping the server.
    if (_isInitialized) ModelStore.instance.watchAppModelSubscriptions(null);
    try {
      _previousAppKitService =
          _appKitLifecycle.service ?? _previousAppKitService;
      await _appKitLifecycle.close();
    } on Object catch (error) {
      _logger.warning('Gateway AppKit cleanup failed: $error');
    }
    final coordinator = _kernelServiceSyncCoordinator;
    _kernelServiceSyncCoordinator = null;

    try {
      await Future.wait<void>([
        _cancelAppSubscriptions(),
        _cancelServiceSubscriptions(),
      ]);
    } finally {
      await coordinator?.close();
    }

    if (_server != null) {
      await _server!.close(force: true);
      _server = null;
    }
    _managedHarnessKitClient?.close(force: true);
    _managedHarnessKitClient = null;

    // The Gateway creates a new bridge on every start, so the host must re-register its handler after a restart
    _authKitBridge?.unregisterHandler();
    _authKitBridge = null;

    _bootstrapResult = null;
    _isRunning = false;

    _statusController.add(
      const GatewayServerStatus(
        state: GatewayServerState.stopped,
        message: 'API Gateway stopped',
      ),
    );

    _logger.info('API Gateway 已停止');
  }

  /// Get the service locator
  RuntimeServiceLocator get serviceLocator {
    _ensureInitialized();
    return _serviceLocator;
  }

  /// Get the KernelService (available after the Gateway starts)
  KernelService? get kernelService => _bootstrapResult?.kernelService;

  /// Get the shared LiteAgentSDK instance (available after the Gateway starts)
  LiteAgentSDK? get liteAgentSdk => _bootstrapResult?.liteAgentSdk;

  void _ensureInitialized() {
    if (!_isInitialized) {
      throw StateError('GatewayHost 未初始化。请先调用 initialize() 方法。');
    }
  }

  /// Check whether the port is available (with a second retry)
  Future<bool> _checkPortAvailable(int port) async {
    if (await _isPortAvailable(port)) {
      return true;
    }

    _logger.info('端口 $port 仍被占用，再次尝试释放...');
    await _killProcessUsingPort(port);
    await Future.delayed(const Duration(milliseconds: 500));

    return await _isPortAvailable(port);
  }

  /// Check whether the port is available
  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind('0.0.0.0', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }

  /// Kill the process occupying the given port
  Future<void> _killProcessUsingPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final output = result.stdout.toString().trim();
          if (output.isEmpty) return;

          final pids = output.split('\n').where((s) => s.isNotEmpty).toSet();
          final selfPid = pid;
          for (final pidStr in pids) {
            final targetPid = int.tryParse(pidStr);
            if (targetPid != null && targetPid != selfPid) {
              _logger.info('检测到端口 $port 被占用，正在终止进程 PID: $targetPid');
              try {
                Process.killPid(targetPid, ProcessSignal.sigterm);
                await Future.delayed(const Duration(milliseconds: 100));
                try {
                  Process.killPid(targetPid, ProcessSignal.sigkill);
                } catch (_) {}
              } catch (e) {
                _logger.warning('无法终止进程 PID: $targetPid, 错误: $e');
              }
            }
          }
        }
      } else if (Platform.isWindows) {
        final result = await Process.run('netstat', ['-ano']);
        if (result.exitCode == 0) {
          final lines = result.stdout.toString().split('\n');
          final pidsToKill = <String>{};
          final selfPid = pid.toString();
          for (final line in lines) {
            if (line.contains(':$port') && line.contains('LISTENING')) {
              final parts = line.trim().split(RegExp(r'\s+'));
              if (parts.isNotEmpty && parts.last != selfPid) {
                pidsToKill.add(parts.last);
              }
            }
          }
          for (final pidStr in pidsToKill) {
            _logger.info('检测到端口 $port 被占用，正在终止进程 PID: $pidStr');
            await Process.run('taskkill', ['/F', '/PID', pidStr]);
          }
        }
      }
    } catch (e) {
      _logger.warning('清理端口时发生错误: $e');
    }
  }

  /// Subscribe to the change Stream of AppCatalogProvider
  ///
  /// When the app list changes, push the latest app metadata as a preset to
  /// LiteAgent / the kernel.
  void _subscribeAppChanges(KernelBootstrapResult bootstrapResult) {
    final kernelService = bootstrapResult.kernelService;
    if (kernelService == null) return;

    _appCatalogSub = _appCatalog.changes.listen((_) {
      _syncAppPresetsToKernel(bootstrapResult, source: 'App 列表变更')
          .then((_) {
            _logger.info('App 列表变更已同步到 Kernel');
          })
          .catchError((e) {
            _logger.warning('同步 App 列表到 Kernel 失败: $e');
          });
    });
  }

  /// Subscribe to remote model changes of ModelStore
  void _subscribeRemoteModelChanges() {
    _remoteModelsSub = ModelStore.instance.remoteModelsChanged.listen((_) {
      unawaited(syncServicesToKernelAndWait(source: '远端模型'));
    });
  }

  /// Subscribe to external service status changes and sync the configuration to the kernel dynamically
  ///
  /// Listen to all service state changes through the unified serviceStatusStream of ServiceLocator,
  /// and push the latest configuration to the kernel when a service starts or stops.
  void _subscribeServiceStatusChanges(KernelBootstrapResult bootstrapResult) {
    _logger.info(
      'Gateway installing service status subscription: '
      'kernelServiceAvailable=${bootstrapResult.kernelService != null}, '
      'hasExistingSubscription=${_serviceStatusSub != null}',
    );
    _serviceStatusSub = _serviceLocator.serviceStatusStream.listen((event) {
      _logger.info('Gateway received service status event: $event');
      if (event.state == ServiceState.running ||
          event.state == ServiceState.stopped) {
        unawaited(
          syncServicesToKernelAndWait(
            source: ApiConfig.getDisplayName(event.serviceKey),
          ),
        );
      }
    });
  }

  /// Request syncing all current service configurations to the Kernel, and wait for the coalescing queue to drain.
  ///
  /// New states arriving during synchronization trigger an extra round; therefore when the Future completes,
  /// the Kernel has read the latest ServiceLocator state corresponding to this batch of events.
  Future<void> syncServicesToKernelAndWait({String source = '显式请求'}) {
    final result = _bootstrapResult;
    final coordinator = _kernelServiceSyncCoordinator;
    if (result?.kernelService == null || coordinator == null) {
      _logger.info('$source 服务状态变更跳过同步: kernelService 尚未可用');
      return Future<void>.value();
    }
    return coordinator.requestSync(source);
  }

  /// Called on remote model changes to sync the latest model list to the Kernel
  ///
  /// This entry is kept for the host to trigger explicitly (a fallback beyond the ModelStore event stream).
  Future<void> notifyRemoteModelsChanged() {
    return syncServicesToKernelAndWait(source: '远端模型');
  }

  Future<void> _syncAppPresetsToKernel(
    KernelBootstrapResult bootstrapResult, {
    required String source,
  }) async {
    final kernelService = bootstrapResult.kernelService;
    if (kernelService == null) return;

    final apps = await _appCatalog.getAppInfoList();

    // Temporarily commented out; to be re-enabled once app message forwarding is opened
    final List<PresetOpenSpec> presets =
        []; // apps.map(_buildAppPresetOpenSpec).toList(growable: false);
    await kernelService.setPresetOpenSpecList(presets);
    _logger.info('$source 已同步 ${presets.length} 个 app preset 到 Kernel');
  }

  PresetOpenSpec _buildAppPresetOpenSpec(AppInfo app) {
    final description = app.description.trim().isEmpty
        ? '无描述'
        : app.description.trim();
    return PresetOpenSpec(
      systemPrompt:
          'AgentOS app preset\n'
          'bundleId: ${app.bundleId}\n'
          'name: ${app.name}\n'
          'version: ${app.version}\n'
          'description: $description\n'
          'Use this metadata when the user asks about or refers to this app.',
    );
  }

  /// Cancel the app list change subscription
  Future<void> _cancelAppSubscriptions() async {
    final appCatalogSub = _appCatalogSub;
    final remoteModelsSub = _remoteModelsSub;
    _appCatalogSub = null;
    _remoteModelsSub = null;
    await Future.wait<void>([
      if (appCatalogSub != null) appCatalogSub.cancel(),
      if (remoteModelsSub != null) remoteModelsSub.cancel(),
    ]);
  }

  /// Cancel the service state change subscription
  Future<void> _cancelServiceSubscriptions() async {
    final serviceStatusSub = _serviceStatusSub;
    _serviceStatusSub = null;
    await serviceStatusSub?.cancel();
  }

  /// Release resources
  Future<void> dispose() async {
    await stop();
    _previousAppKitService = null;
    await _statusController.close();
    _isInitialized = false;
  }
}
