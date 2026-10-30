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

/// Gateway 服务器状态
enum GatewayServerState { stopped, starting, running, error }

/// Gateway 服务器状态信息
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

/// Gateway 启动失败原因
enum GatewayStartFailureKind {
  /// 端口被其他程序占用且无法释放
  portInUse,

  /// 核心服务初始化错误（如 SQLite 原生库加载失败、数据目录不可写等）
  coreInitError,
}

/// Gateway 启动失败详情
class GatewayStartFailure {
  final GatewayStartFailureKind kind;
  final Object? error;

  const GatewayStartFailure(this.kind, [this.error]);

  @override
  String toString() =>
      'GatewayStartFailure(${kind.name}'
      '${error != null ? ", $error" : ""})';
}

/// AgentOS API Gateway 宿主
///
/// 原 agentos_desktop 的 AgentOSGatewayService 下沉实现：
/// - 统一的 HTTP 服务器管理（in-process shelf server）
/// - KernelBootstrap 引导与运行时配置
/// - 服务状态 / 应用列表 / 远端模型变更向 kernel 的同步
///
/// 与桌面版差异：
/// - 应用列表来自 [AppCatalogProvider]（不再直接依赖 Bundled/Installed services）
/// - 端口占用不再弹 UI，对外只返回 false，由宿主决定提示方式
class GatewayHost {
  static final Logger _logger = AppLogger.gateway;

  GatewayHost._();

  static GatewayHost? _instance;

  /// 获取单例实例
  static GatewayHost get instance => _instance ??= GatewayHost._();

  /// HTTP 服务器
  HttpServer? _server;

  /// AuthKit service reference (available after start)
  AuthKitService? _authKitService;

  /// App authorization delivery bridge (available after start)
  AuthKitBridge? _authKitBridge;

  /// Shared NotifyKit center. Available after [initialize].
  NotifyKitService? _notifyKitService;

  /// 服务定位器
  late final RuntimeServiceLocator _serviceLocator;
  late final Future<KernelBootstrapResult> _bootstrapFuture;

  /// 内核引导结果（start() 后可用）
  KernelBootstrapResult? _bootstrapResult;

  /// 当前端口
  int _port = ApiConfig.defaultPort;

  /// 监听地址（默认全网卡，宿主可在 initialize 时改为 loopback）
  InternetAddress _bindAddress = InternetAddress.anyIPv4;

  bool _isInitialized = false;
  bool _isRunning = false;

  /// 最近一次 start() 失败的原因（start() 返回 false 后可读）
  GatewayStartFailure? lastStartFailure;

  final _statusController = StreamController<GatewayServerStatus>.broadcast();

  /// App 列表变更订阅
  StreamSubscription? _appCatalogSub;

  /// 远端模型变更订阅
  StreamSubscription? _remoteModelsSub;

  /// 统一服务状态变更订阅
  StreamSubscription? _serviceStatusSub;

  /// Kernel 服务配置同步协调器（Gateway 每次 start 创建，stop 时关闭）
  KernelServiceSyncCoordinator? _kernelServiceSyncCoordinator;

  /// 是否已初始化
  bool get isInitialized => _isInitialized;

  /// 是否正在运行
  bool get isRunning => _isRunning;

  /// 当前端口
  int get currentPort => _port;

  /// API 基础地址
  String get baseUrl => ApiConfig.getBaseUrl(_port);

  /// 服务状态流
  Stream<GatewayServerStatus> get statusStream => _statusController.stream;

  /// AuthKit session service (available after start)
  AuthKitService? get authKitService => _authKitService;

  /// AuthKit 授权投递桥（Gateway 启动后可用）。
  ///
  /// 宿主需在 UI 就绪后调用 [AuthKitBridge.registerHandler]，
  /// 否则 SDK 投递会得到 `desktop_not_ready`。
  AuthKitBridge? get authKitBridge => _authKitBridge;

  NotifyKitService? get notifyKitService => _notifyKitService;

  /// Internal AppKit token used by the Harness sidecar to call ToolKit.
  /// This is intentionally not part of the public service locator contract.
  String? get harnessAgentosToken => _harnessAgentosToken;

  /// Bundle IDs with an explicit HarnessKit tool policy or client override.
  ///
  /// AppKit registration grants access to the shared runtime independently.
  Set<String> get harnessKitBundles => <String>{
    ..._harnessKitClientRegistry.registeredBundleIds,
    ..._harnessKitAppToolkits.keys,
    if (_enableHarness) defaultHarnessKitBundleId,
  };

  /// Configures the tool policy for an App using the shared HarnessKit runtime.
  ///
  /// This does not grant or revoke HarnessKit access. Every valid AppKit
  /// bundle can use the shared runtime. `toolkitEnabled: false` forces an empty
  /// tool allow-list for that bundle's run requests.
  void registerHarnessKitApp(String bundleId, {bool toolkitEnabled = true}) {
    _validateHarnessKitBundleId(bundleId);
    if (bundleId == defaultHarnessKitBundleId) return;
    _harnessKitAppToolkits[bundleId] = toolkitEnabled;
  }

  /// Removes an App-specific HarnessKit tool policy.
  void unregisterHarnessKitApp(String bundleId) {
    _harnessKitAppToolkits.remove(bundleId);
  }

  void _validateHarnessKitBundleId(String bundleId) {
    if (bundleId.trim() != bundleId ||
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(bundleId)) {
      throw ArgumentError.value(
        bundleId,
        'bundleId',
        'is not a safe bundle ID',
      );
    }
  }

  /// Registers an explicit client override for custom Gateway hosts.
  /// AgentOS-managed Apps use [registerHarnessKitApp] and share the host
  /// runtime instead.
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

  /// Kernel 数据存储根目录（绝对路径）
  String? _dataPath;

  /// 应用目录提供方
  AppCatalogProvider _appCatalog = const EmptyAppCatalog();

  /// 是否启动并挂载宿主唯一的 HarnessKit sidecar。
  bool _enableHarness = false;
  int _harnessPort = ApiConfig.defaultHarnessPort;
  String? _harnessAgentosToken;
  HarnessKitClient? _managedHarnessKitClient;
  final HarnessKitClientRegistry _harnessKitClientRegistry =
      HarnessKitClientRegistry();
  final Map<String, bool> _harnessKitAppToolkits = <String, bool>{};

  /// 初始化网关服务
  ///
  /// 配置服务定位器和端口，但不启动服务器。
  /// [dataPath] 用于指定 Kernel Hive/SQLite 的绝对存储目录，
  /// 避免 Release 模式下因 CWD 不可写导致 Gateway 启动失败。
  /// [appCatalog] 应用目录提供方（desktop 注入第三方应用，embedding 留空）。
  /// [exposeLan] 是否对局域网开放（false 时仅监听 127.0.0.1）。
  /// [enableHarness] 是否启动并挂载内置 HarnessKit runtime。
  /// [harnessPort] 内置 HarnessKit sidecar 的 loopback 端口。
  /// 声明 HarnessKit 的安装型 App 只注册调用身份，并复用同一个 sidecar。
  void initialize({
    int? port,
    String? dataPath,
    AppCatalogProvider? appCatalog,
    bool exposeLan = true,
    bool enableHarness = true,
    int? harnessPort,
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
    _port = port ?? ApiConfig.defaultPort;
    _dataPath = dataPath;
    _enableHarness = enableHarness;
    _harnessPort = harnessPort ?? ApiConfig.defaultHarnessPort;
    _notifyKitService = notifyKitService ?? NotifyKitService();
    _harnessAgentosToken = null;
    _bindAddress = exposeLan
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;

    final runtimeConfig = _buildRuntimeConfig();
    _bootstrapFuture = KernelBootstrap.createKernel(
      _serviceLocator,
      runtime: runtimeConfig,
    );
    _isInitialized = true;
    _logger.info('网关服务初始化完成 (dataPath: ${_dataPath ?? "default"})');
  }

  /// 构造 Kernel 运行时配置，使用绝对路径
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

  /// 启动网关服务器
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
      // 启动前先清理端口占用（处理旧实例隐藏在后台的情况）
      await _killProcessUsingPort(_port);
      await Future.delayed(const Duration(milliseconds: 300));

      // 检查端口是否可用（含二次重试）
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

      // 创建请求处理器
      final handler = createGatewayHandler(
        serviceLocator: _serviceLocator,
        kernelFuture: kernelFuture,
        liteAgentSdk: liteAgentSdk,
        enableLogging: true,
        enableCors: true,
        gatewayPort: _port,
        harnessKitClient: harnessKitClient,
        harnessKitClientRegistry: _harnessKitClientRegistry,
        harnessKitAppToolkits: _harnessKitAppToolkits,
        onAuthKitReady: (service) {
          _authKitService = service;
        },
        onAuthKitBridgeReady: (bridge) {
          _authKitBridge = bridge;
        },
        onHarnessKitReady: (token) {
          _harnessAgentosToken = token;
        },
        notifyKitService: _notifyKitService,
        onNotifyKitReady: (service) {
          _notifyKitService = service;
        },
      );

      // 启动服务器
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
      ModelStore.instance.kernelServicesSync = (source) {
        return syncServicesToKernelAndWait(source: source);
      };

      // 订阅 app 列表变更，实时更新 kernel
      _subscribeAppChanges(bootstrapResult);
      _logger.info('Gateway start: app change subscriptions installed');

      // 订阅远端模型变更（ModelStore），同步模型配置到 kernel
      _subscribeRemoteModelChanges();

      // 订阅外部服务状态变更，动态同步配置到 kernel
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
      // 端口检测已通过，此处异常属于核心服务初始化失败
      // （如 SQLite 原生库加载失败、数据目录不可写、shelf 绑定异常等），
      // 不应被上层误报为"端口被占用"。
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

  /// 停止网关服务器
  Future<void> stop() async {
    ModelStore.instance.kernelServicesSync = null;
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

    // Gateway 每次 start 会新建 bridge，宿主需在重启后重新注册处理器
    _authKitBridge?.unregisterHandler();
    _authKitBridge = null;
    _harnessAgentosToken = null;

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

  /// 获取服务定位器
  RuntimeServiceLocator get serviceLocator {
    _ensureInitialized();
    return _serviceLocator;
  }

  /// 获取 KernelService（Gateway 启动后可用）
  KernelService? get kernelService => _bootstrapResult?.kernelService;

  /// 获取共享 LiteAgentSDK 实例（Gateway 启动后可用）
  LiteAgentSDK? get liteAgentSdk => _bootstrapResult?.liteAgentSdk;

  void _ensureInitialized() {
    if (!_isInitialized) {
      throw StateError('GatewayHost 未初始化。请先调用 initialize() 方法。');
    }
  }

  /// 检查端口是否可用（含二次重试）
  Future<bool> _checkPortAvailable(int port) async {
    if (await _isPortAvailable(port)) {
      return true;
    }

    _logger.info('端口 $port 仍被占用，再次尝试释放...');
    await _killProcessUsingPort(port);
    await Future.delayed(const Duration(milliseconds: 500));

    return await _isPortAvailable(port);
  }

  /// 检查端口是否可用
  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind('0.0.0.0', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }

  /// 终止占用指定端口的进程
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

  /// 订阅 AppCatalogProvider 的变更 Stream
  ///
  /// 当 app 列表发生变化时，将最新 app 元数据以 preset 形式推送到
  /// LiteAgent / kernel。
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

  /// 订阅 ModelStore 远端模型变更
  void _subscribeRemoteModelChanges() {
    _remoteModelsSub = ModelStore.instance.remoteModelsChanged.listen((_) {
      unawaited(syncServicesToKernelAndWait(source: '远端模型'));
    });
  }

  /// 订阅外部服务状态变更，动态同步配置到 kernel
  ///
  /// 通过 ServiceLocator 的统一 serviceStatusStream 监听所有服务状态变化，
  /// 当服务启动或停止时将最新配置推送到 kernel。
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

  /// 请求将当前所有服务配置同步到 Kernel，并等待合并队列排空。
  ///
  /// 同步过程中到达的新状态会触发额外一轮同步；因此 Future 完成时，
  /// Kernel 已读取这一批事件对应的最新 ServiceLocator 状态。
  Future<void> syncServicesToKernelAndWait({String source = '显式请求'}) {
    final result = _bootstrapResult;
    final coordinator = _kernelServiceSyncCoordinator;
    if (result?.kernelService == null || coordinator == null) {
      _logger.info('$source 服务状态变更跳过同步: kernelService 尚未可用');
      return Future<void>.value();
    }
    return coordinator.requestSync(source);
  }

  /// 远端模型变更时调用，将最新模型列表同步到 Kernel
  ///
  /// 保留该入口供宿主显式触发（ModelStore 事件流之外的兜底）。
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

    // 临时注释，等待App转发消息开放后再重新开放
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

  /// 取消 app 列表变更订阅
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

  /// 取消服务状态变更订阅
  Future<void> _cancelServiceSubscriptions() async {
    final serviceStatusSub = _serviceStatusSub;
    _serviceStatusSub = null;
    await serviceStatusSub?.cancel();
  }

  /// 释放资源
  Future<void> dispose() async {
    await stop();
    await _statusController.close();
    _isInitialized = false;
  }
}
