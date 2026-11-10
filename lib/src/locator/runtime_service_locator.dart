import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';

// agentos_api 同样导出了 ModelTask（task=chat/embedding/asr/tts），但 runtime
// 的 ModelTask 还携带端口分配等本地信息，故在此隐藏 api 包的 ModelTask。
import 'package:agentos_api/agentos_api.dart' hide ModelTask;

import '../apps/app_catalog_provider.dart';
import '../logging/app_logger.dart';
import '../model/local_max_output_tokens.dart';
import '../model/model_provider.dart';
import '../model/model_repository.dart'
    show ModelTask, Modality, ModelCapabilities, ModelRepository;
import '../model/model_store.dart';
import '../nearby/peer_discovery_service.dart';
import '../nearby/file_transfer_service.dart';
import '../nearby/transfer_http_server.dart'
    show AvatarProvider, PairingRequest, PendingPairingRequest;
import '../nearby/tls_certificate_manager.dart';
import '../storage/hive_storage.dart';
import '../storage/model_records.dart';
import '../supervisor/services/agent_server_service.dart';
import '../supervisor/services/embedding_service.dart';
import '../supervisor/services/llama_service.dart';
import '../supervisor/services/opentool_daemon_service.dart';
import '../supervisor/services/tts_service.dart';
import '../supervisor/services/whisper_service.dart';

/// AgentOS Runtime 服务定位器
///
/// 原 agentos_desktop 的 DesktopServiceLocator 下沉实现：
/// - 服务端口与状态来自 runtime 受管服务；
/// - 远端模型来自 [ModelStore]（替代原 GetX ModelManagerController）；
/// - 应用列表来自 [AppCatalogProvider]（desktop 注入第三方应用，embedding 为空）。
class RuntimeServiceLocator implements AgentOSServiceLocator, NearbyServiceLocator, AppModelStore {
  static final _logger = AppLogger.gateway;

  RuntimeServiceLocator({
    AppCatalogProvider appCatalog = const EmptyAppCatalog(),
  }) : _appCatalog = appCatalog {
    _initServiceStatusStream();
  }

  AppCatalogProvider _appCatalog;

  /// Optional AppDaemon bridge for dynamically discovered app-opentool Apps.
  /// The desktop host attaches it after AppDaemon and AdminServer initialize.
  AppOpenToolProvider? appOpenToolProvider;

  /// 应用目录提供方（宿主可在初始化后替换）
  AppCatalogProvider get appCatalog => _appCatalog;
  set appCatalog(AppCatalogProvider provider) => _appCatalog = provider;

  // =========================================================================
  // NearbyServiceLocator implementation
  // =========================================================================

  UserProfile? _userProfile;
  String _deviceFingerprint = '';
  String _deviceDisplayName = '';
  bool _nearbyTransferEnabled = false;
  final _nearbyTransferEnabledController = StreamController<bool>.broadcast();
  final _userProfileChangedController =
      StreamController<UserProfile?>.broadcast();

  AvatarProvider? _avatarProvider;

  PeerDiscoveryService? _peerDiscoveryService;
  FileTransferService? _fileTransferService;
  TlsCertificateManager? _tlsCertManager;
  String? _saveDirectory;

  final Map<String, DiscoveryRegistration> _savedRegistrations = {};
  final _peerEventProxy = StreamController<PeerDeviceEvent>.broadcast();
  StreamSubscription<PeerDeviceEvent>? _peerEventPipe;

  /// 接收策略由定位器持有：宿主可能在附近传输服务创建之前设置策略，
  /// 服务也会随开关被销毁/重建，策略不能跟着服务一起丢失。
  /// key 为 bundleId，null 对应 [_defaultReceivePolicyKey]。
  static const String _defaultReceivePolicyKey = '_default';
  final Map<String, FileReceivePolicy> _receivePolicies = {};

  /// 文件传输相关事件流的稳定代理：订阅者拿到的流不随服务重建而失效。
  final _pendingTransferProxy =
      StreamController<PendingTransferRequest>.broadcast();
  final _fileProgressProxy = StreamController<TransferSession>.broadcast();
  final _pairingProxy = StreamController<PendingPairingRequest>.broadcast();
  final List<StreamSubscription<dynamic>> _fileServicePipes = [];

  /// Current user profile (synchronous access for local queries).
  UserProfile? get userProfile => _userProfile;

  /// Desktop 宿主注入当前用户信息
  void setUserProfile(UserProfile? profile) {
    _userProfile = profile;
    _peerDiscoveryService?.updateLocalProfile(profile);
    _userProfileChangedController.add(profile);
    _fileTransferService?.setLocalDeviceInfo(
      fingerprint: _deviceFingerprint,
      alias: profile?.name ?? _deviceDisplayName,
      deviceModel: _deviceDisplayName,
      avatarUrl: profile?.avatarUrl,
    );
  }

  /// Desktop 宿主注入头像数据提供回调。
  /// 动态传播到运行中的 FileTransferService / TransferHttpServer，
  /// 确保登录后立即生效。
  void setAvatarProvider(AvatarProvider? provider) {
    _avatarProvider = provider;
    _fileTransferService?.avatarProvider = provider;
  }

  /// Desktop 宿主注入设备指纹
  void setDeviceFingerprint(String fingerprint) {
    _deviceFingerprint = fingerprint;
  }

  /// Desktop 宿主注入设备显示名
  void setDeviceDisplayName(String name) {
    _deviceDisplayName = name;
    _peerDiscoveryService?.updateDeviceName(name);
  }

  Future<void>? _nearbyReadyFuture;

  /// Desktop 宿主更新附近传输开关
  void setNearbyTransferEnabled(bool enabled) {
    if (_nearbyTransferEnabled == enabled) return;
    _nearbyTransferEnabled = enabled;
    _nearbyTransferEnabledController.add(enabled);
    if (enabled) {
      _nearbyReadyFuture = _startNearbyServices();
    } else {
      _nearbyReadyFuture = null;
      _stopNearbyServices();
    }
  }

  /// Awaits until nearby services are fully started.
  Future<void> get nearbyReady async {
    await _nearbyReadyFuture;
  }


  Future<void> _startNearbyServices() async {
    final hiveDir = HiveStorage.hiveDir;
    final certDir = hiveDir != null
        ? Directory(hiveDir).parent.path
        : Directory.systemTemp.path;

    _tlsCertManager ??= TlsCertificateManager(baseDir: certDir);
    await _tlsCertManager!.initialize();

    if (_deviceFingerprint.isEmpty) {
      _deviceFingerprint = _tlsCertManager!.fingerprint;
    }

    try {
      _peerEventPipe?.cancel();
      _peerDiscoveryService?.dispose();
      _peerDiscoveryService = PeerDiscoveryService(
        deviceFingerprint: _deviceFingerprint,
        deviceDisplayName: _deviceDisplayName,
        userProfile: _userProfile,
      );
      await _peerDiscoveryService!.start();

      _peerEventPipe = _peerDiscoveryService!.peerEventStream.listen(
        _peerEventProxy.add,
      );

      for (final reg in _savedRegistrations.values) {
        _peerDiscoveryService!.registerApp(reg);
      }

      final saveDir = _saveDirectory ?? _defaultDownloadsDir;
      _retireFileTransferService(_fileTransferService);
      final service = FileTransferService(
        peerDiscoveryService: _peerDiscoveryService!,
        certManager: _tlsCertManager!,
        saveBaseDir: saveDir,
        avatarProvider: _avatarProvider,
      );
      _fileTransferService = service;

      // 服务开始监听前先恢复接收策略并接上事件代理，避免出现策略缺省(自动接收)的窗口。
      _applyReceivePolicies(service);
      _attachFileServicePipes(service);
      await service.start();

      _fileTransferService!.setLocalDeviceInfo(
        fingerprint: _deviceFingerprint,
        alias: _userProfile?.name ?? _deviceDisplayName,
        deviceModel: _deviceDisplayName,
        avatarUrl: _userProfile?.avatarUrl,
      );
    } catch (e) {
      _logger.warning('Failed to start nearby services: $e');
      _peerEventPipe?.cancel();
      _peerDiscoveryService?.dispose();
      _peerDiscoveryService = null;
      _retireFileTransferService(null);
      _fileTransferService = null;
    }
  }

  /// 把已保存的接收策略应用到（新建的）文件传输服务。
  void _applyReceivePolicies(FileTransferService service) {
    for (final entry in _receivePolicies.entries) {
      service.setReceivePolicy(
        entry.value,
        bundleId: entry.key == _defaultReceivePolicyKey ? null : entry.key,
      );
    }
  }

  /// 将服务的事件流转发到定位器持有的稳定代理流。
  void _attachFileServicePipes(FileTransferService service) {
    _fileServicePipes
      ..add(service.pendingTransferStream.listen(_pendingTransferProxy.add))
      ..add(service.progressStream.listen(_fileProgressProxy.add))
      ..add(service.pairingRequestStream.listen(_pairingProxy.add));
  }

  /// 停用旧的文件传输服务并断开其事件管道。
  ///
  /// 管道要等 `stop()` 完成之后才断开：停止时服务会为进行中的会话发出
  /// cancelled 事件，这些事件仍需转发给订阅者（通知、历史记录等）。
  void _retireFileTransferService(FileTransferService? service) {
    final pipes = List<StreamSubscription<dynamic>>.of(_fileServicePipes);
    _fileServicePipes.clear();

    Future<void> cancelPipes() async {
      // 让已排队的事件先投递完毕。
      await Future<void>.delayed(Duration.zero);
      for (final pipe in pipes) {
        await pipe.cancel();
      }
    }

    if (service == null) {
      unawaited(cancelPipes());
    } else {
      unawaited(service.stop().whenComplete(cancelPipes));
    }
  }

  static String get _defaultDownloadsDir {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    return '$home${Platform.pathSeparator}Downloads';
  }

  void _stopNearbyServices() {
    _peerEventPipe?.cancel();
    _peerEventPipe = null;
    _peerDiscoveryService?.dispose();
    _peerDiscoveryService = null;
    _retireFileTransferService(_fileTransferService);
    _fileTransferService = null;
  }

  @override
  Future<UserProfile?> getUserProfile() async => _userProfile;

  @override
  Stream<UserProfile?> get userProfileChangedStream =>
      _userProfileChangedController.stream;

  @override
  String get deviceFingerprint => _deviceFingerprint;

  @override
  String get deviceDisplayName => _deviceDisplayName;

  @override
  bool get nearbyTransferEnabled => _nearbyTransferEnabled;

  @override
  Stream<bool> get nearbyTransferEnabledStream =>
      _nearbyTransferEnabledController.stream;

  @override
  List<PeerDevice> get discoveredPeers =>
      _peerDiscoveryService?.discoveredPeers ?? const [];

  @override
  Stream<PeerDeviceEvent> get peerEventStream => _peerEventProxy.stream;

  @override
  PeerDevice selfDeviceAsPeer({String? excludeBundleId}) {
    final allRegs = _peerDiscoveryService?.registeredApps ?? const [];
    final apps = allRegs
        .where((r) => r.bundleId != excludeBundleId)
        .map((r) => PeerApp(
              bundleId: r.bundleId,
              userId: r.userId,
              username: r.username,
              appName: r.appName,
            ))
        .toList();

    return PeerDevice(
      deviceId: _deviceFingerprint,
      name: _userProfile?.name ?? _deviceDisplayName,
      avatarUrl: _userProfile?.avatarUrl,
      deviceName: _deviceDisplayName,
      deviceType: 'desktop',
      host: '127.0.0.1',
      port: PeerDiscoveryService.multicastPort,
      apps: apps,
    );
  }

  @override
  void registerDiscoveryApp(DiscoveryRegistration registration) {
    _savedRegistrations[registration.bundleId] = registration;
    _peerDiscoveryService?.registerApp(registration);
  }

  @override
  void unregisterDiscoveryApp(String bundleId) {
    _savedRegistrations.remove(bundleId);
    _peerDiscoveryService?.unregisterApp(bundleId);
  }

  @override
  List<DiscoveryRegistration> get registeredApps =>
      _peerDiscoveryService?.registeredApps ?? const [];

  @override
  @override
  Future<TransferSession> sendFiles({
    required String targetDeviceId,
    required String bundleId,
    required List<TransferFileInfo> files,
    String? userId,
    String? targetBundleId,
    String? targetHost,
    int? targetPort,
  }) async {
    if (_fileTransferService == null) {
      return TransferSession(
        transferId: 'err-${DateTime.now().millisecondsSinceEpoch}',
        targetDeviceId: targetDeviceId,
        bundleId: bundleId,
        userId: userId,
        targetBundleId: targetBundleId,
        files: files,
        state: TransferState.failed,
        errorMessage: 'Transfer service not running',
      );
    }
    final session = await _fileTransferService!.sendFiles(
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      files: files,
      userId: userId,
      targetBundleId: targetBundleId,
      targetHost: targetHost,
      targetPort: targetPort,
    );
    _autoRecordSendHistory(session, targetDeviceId);
    return session;
  }

  /// Auto-record send history when a transfer finishes.
  void _autoRecordSendHistory(TransferSession session, String targetDeviceId) {
    if (session.state != TransferState.completed &&
        session.state != TransferState.failed) {
      // Still in progress; listen for completion.
      StreamSubscription<TransferSession>? sub;
      sub = _fileTransferService?.progressStream.listen((update) {
        if (update.transferId != session.transferId) return;
        if (update.state == TransferState.completed ||
            update.state == TransferState.failed ||
            update.state == TransferState.cancelled) {
          sub?.cancel();
          _writeSendHistory(update, targetDeviceId);
        }
      });
      return;
    }
    _writeSendHistory(session, targetDeviceId);
  }

  void _writeSendHistory(TransferSession session, String targetDeviceId) {
    final peer = discoveredPeers
        .where((p) => p.deviceId == targetDeviceId)
        .firstOrNull;
    final record = TransferHistoryRecord(
      id: session.transferId,
      direction: TransferDirection.send,
      peerDeviceId: targetDeviceId,
      peerName: peer?.name ?? targetDeviceId,
      peerAvatarUrl: peer?.avatarUrl,
      files: session.files
          .map((f) => TransferHistoryFile(
                fileName: f.fileName,
                size: f.size,
                filePath: f.filePath,
              ))
          .toList(),
      totalSize: session.files.fold(0, (sum, f) => sum + f.size),
      state: session.state,
      timestamp: DateTime.now(),
    );
    addTransferHistory(record);
  }

  /// Transfer progress stream for UI monitoring.
  @override
  Stream<TransferSession>? get fileTransferProgressStream =>
      _fileProgressProxy.stream;

  /// Raw pending transfer request stream (includes accept/decline callbacks).
  /// Also triggers automatic receive-history recording on transfer completion.
  ///
  /// 流由定位器持有，附近传输开关切换（服务重建）后订阅依旧有效。
  Stream<PendingTransferRequest>? get pendingTransferRequestStream =>
      _pendingTransferProxy.stream.map((req) {
        _autoRecordReceiveHistory(req);
        return req;
      });

  /// 配对请求事件流（同样不随服务重建而失效）
  Stream<PendingPairingRequest>? get pairingRequestStream =>
      _pairingProxy.stream;

  /// 通过 HTTPS 向指定 IP 发送配对请求
  Future<PairingRequest?> sendPairingRequest({
    required String targetHost,
    int targetPort = 53417,
  }) async {
    final client = HttpClient();
    client.badCertificateCallback = (_, __, ___) => true;
    client.connectionTimeout = const Duration(seconds: 5);

    try {
      final uri = Uri.parse('https://$targetHost:$targetPort/api/localsend/v2/pair-request');
      final request = await client.postUrl(uri);
      request.headers.contentType = ContentType.json;

      final body = jsonEncode({
        'fingerprint': _deviceFingerprint,
        'alias': _userProfile?.name ?? _deviceDisplayName,
        'deviceModel': _deviceDisplayName,
        'port': _fileTransferService?.serverPort ?? 53417,
        'avatarUrl': _userProfile?.avatarUrl,
      });
      request.write(body);

      final response = await request.close().timeout(const Duration(seconds: 35));
      if (response.statusCode != 200) {
        _logger.warning('Pairing request rejected: status=${response.statusCode}');
        return null;
      }

      final responseBody = await utf8.decoder.bind(response).join();
      final payload = jsonDecode(responseBody) as Map<String, dynamic>;
      final accepted = payload['accepted'] as bool? ?? false;
      if (!accepted) return null;

      return PairingRequest(
        fingerprint: payload['fingerprint'] as String? ?? '',
        alias: payload['alias'] as String? ?? '',
        deviceModel: payload['deviceModel'] as String? ?? '',
        host: targetHost,
        port: payload['port'] as int? ?? targetPort,
        avatarUrl: payload['avatarUrl'] as String?,
      );
    } catch (e) {
      _logger.warning('Failed to send pairing request to $targetHost: $e');
      return null;
    } finally {
      client.close();
    }
  }

  /// Cancel an active file transfer.
  Future<bool> cancelFileTransfer(String transferId) async =>
      await _fileTransferService?.cancelTransfer(transferId) ?? false;

  /// Cancel an active receive session (initiated by the receiver).
  Future<bool> cancelReceiveSession(String sessionId) async =>
      await _fileTransferService?.cancelReceiveSession(sessionId) ?? false;

  // --- Transfer History (scoped by deviceId:userId) ---

  String _historyScope(String? userId) =>
      '$_deviceFingerprint:${userId ?? ''}';

  /// Add a completed transfer to history.
  /// Skips duplicate records with the same [TransferHistoryRecord.id].
  Future<void> addTransferHistory(TransferHistoryRecord record,
      {String? userId}) async {
    if (!HiveStorage.isInitialized) return;
    final box = HiveStorage.transferHistoryBox;
    final scope = _historyScope(userId);
    final list = _loadTransferHistory(box, scope);
    if (list.any((r) => r.id == record.id)) return;
    list.insert(0, record);
    await box.put(scope, jsonEncode(list.map((r) => r.toJson()).toList()));
  }

  /// Get transfer history, newest first.
  List<TransferHistoryRecord> getTransferHistory({String? userId}) {
    if (!HiveStorage.isInitialized) return [];
    final box = HiveStorage.transferHistoryBox;
    return _loadTransferHistory(box, _historyScope(userId));
  }

  /// Delete a single history record.
  Future<bool> deleteTransferHistory(String recordId,
      {String? userId}) async {
    if (!HiveStorage.isInitialized) return false;
    final box = HiveStorage.transferHistoryBox;
    final scope = _historyScope(userId);
    final list = _loadTransferHistory(box, scope);
    final before = list.length;
    list.removeWhere((r) => r.id == recordId);
    if (list.length == before) return false;
    await box.put(scope, jsonEncode(list.map((r) => r.toJson()).toList()));
    return true;
  }

  /// Clear all history for current device scope.
  Future<void> clearTransferHistory({String? userId}) async {
    if (!HiveStorage.isInitialized) return;
    final box = HiveStorage.transferHistoryBox;
    await box.delete(_historyScope(userId));
  }

  List<TransferHistoryRecord> _loadTransferHistory(
      Box<String> box, String scope) {
    final raw = box.get(scope);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list
          .map((e) =>
              TransferHistoryRecord.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (e) {
      _logger.warning('Failed to parse transfer history for $scope: $e');
      return [];
    }
  }

  @override
  void setReceivePolicy(FileReceivePolicy policy, {String? bundleId}) {
    // 先保存再下发：附近传输服务可能尚未创建，或之后会被重建。
    _receivePolicies[bundleId ?? _defaultReceivePolicyKey] = policy;
    _fileTransferService?.setReceivePolicy(policy, bundleId: bundleId);
  }

  @override
  FileReceivePolicy getReceivePolicy({String? bundleId}) {
    if (bundleId != null && _receivePolicies.containsKey(bundleId)) {
      return _receivePolicies[bundleId]!;
    }
    return _receivePolicies[_defaultReceivePolicyKey] ??
        FileReceivePolicy.autoAccept;
  }

  @override
  void setSaveDirectory(String path) {
    _saveDirectory = path;
    _fileTransferService?.saveBaseDir = path;
  }

  final Map<String, PendingTransferRequest> _pendingTransferRequests = {};

  @override
  Stream<IncomingTransferEvent> get incomingTransferStream =>
      _pendingTransferProxy.stream.map((req) {
        if (!req.autoAccepted) {
          _pendingTransferRequests[req.sessionId] = req;
        }
        _autoRecordReceiveHistory(req);
        return IncomingTransferEvent(
          transferId: req.sessionId,
          fromDeviceId: req.senderDeviceId,
          fromName: req.senderAlias,
          sourceBundleId: req.senderBundleId ?? '',
          targetBundleId: req.targetBundleId,
          autoAccepted: req.autoAccepted,
          files: req.files
              .map((f) => ReceivedFileInfo(
                    fileName: f.fileName,
                    size: f.size,
                    savedPath: '',
                  ))
              .toList(),
        );
      });

  /// Auto-record receive history when an incoming transfer completes.
  void _autoRecordReceiveHistory(PendingTransferRequest req) {
    StreamSubscription<TransferSession>? sub;
    sub = _fileProgressProxy.stream.listen((session) {
      if (session.transferId != req.sessionId) return;
      if (session.state == TransferState.completed ||
          session.state == TransferState.failed ||
          session.state == TransferState.cancelled) {
        sub?.cancel();
        _writeReceiveHistory(req, session);
      }
    });
    // 被拒绝/超时的请求不会产生接收会话，也就不会有终态事件：及时取消订阅。
    unawaited(req.accepted.then((accepted) {
      if (!accepted) sub?.cancel();
    }));
  }

  void _writeReceiveHistory(
      PendingTransferRequest req, TransferSession session) {
    String peerName = req.senderAlias;
    String? peerAvatarUrl;
    for (final peer in discoveredPeers) {
      if (peer.deviceId == req.senderDeviceId) {
        peerName = peer.name.isNotEmpty ? peer.name : req.senderHost;
        peerAvatarUrl = peer.avatarUrl;
        break;
      }
    }
    if (peerName.isEmpty) peerName = req.senderHost;

    final saveDir = _saveDirectory ?? _defaultDownloadsDir;
    final record = TransferHistoryRecord(
      id: session.transferId,
      direction: TransferDirection.receive,
      peerDeviceId: req.senderDeviceId,
      peerName: peerName,
      peerAvatarUrl: peerAvatarUrl,
      files: req.files
          .map((f) => TransferHistoryFile(
                fileName: f.fileName,
                size: f.size,
                filePath: '$saveDir${Platform.pathSeparator}${f.fileName}',
              ))
          .toList(),
      totalSize: req.files.fold(0, (sum, f) => sum + f.size),
      state: session.state,
      timestamp: DateTime.now(),
      savedDir: saveDir,
    );
    addTransferHistory(record);
  }

  @override
  bool respondToTransfer(String transferId, bool accept) {
    final req = _pendingTransferRequests.remove(transferId);
    if (req == null) return false;
    if (accept) {
      req.accept();
    } else {
      req.decline();
    }
    return true;
  }

  final _serviceStatusController =
      StreamController<ServiceStatusEvent>.broadcast();
  final List<StreamSubscription> _serviceStatusSubs = [];

  @override
  Stream<ServiceStatusEvent> get serviceStatusStream =>
      _serviceStatusController.stream;

  void _initServiceStatusStream() {
    _serviceStatusSubs.add(
      AgentServerService.instance.statusStream.listen((status) {
        _serviceStatusController.add(ServiceStatusEvent(
          serviceKey: ApiConfig.serviceLiteagent,
          state: _mapAgentServerState(status.state),
          port: status.port,
          message: status.message,
        ));
      }),
    );

    _serviceStatusSubs.add(
      OpentoolDaemonService.instance.statusStream.listen((status) {
        _serviceStatusController.add(ServiceStatusEvent(
          serviceKey: ApiConfig.serviceOpentool,
          state: _mapOpentoolDaemonState(status.state),
          port: status.port,
          message: status.message,
        ));
      }),
    );

    _serviceStatusSubs.add(
      EmbeddingService.instance.statusStream.listen((status) {
        final event = ServiceStatusEvent(
          serviceKey: ApiConfig.serviceEmbeddings,
          state: _mapEmbeddingServiceState(status.state),
          port: status.embeddingPort,
          message: status.message,
        );
        _logger.info(
          'RuntimeServiceLocator forwarding embeddings status: '
          'state=${status.state.name}, '
          'message=${status.message}, '
          'serviceEvent=$event, '
          'embeddingIsRunning=${EmbeddingService.instance.isRunning}',
        );
        _serviceStatusController.add(event);
      }),
    );

    _serviceStatusSubs.add(
      LlamaService.instance.statusStream.listen((status) {
        _serviceStatusController.add(ServiceStatusEvent(
          serviceKey: _llamaModelTypeToServiceKey(status.modelType)
              ?? ApiConfig.serviceLlmChat,
          state: _mapLlamaServerState(status.state),
          port: status.port,
          message: status.message,
          modelId: status.modelId,
          modelType: status.modelType?.name,
        ));
      }),
    );

    _serviceStatusSubs.add(
      WhisperService.instance.statusStream.listen((status) {
        _serviceStatusController.add(ServiceStatusEvent(
          serviceKey: ApiConfig.serviceLlmAsr,
          state: _mapWhisperServerState(status.state),
          port: status.port,
          message: status.message,
          modelId: status.modelId,
          modelType: ModelTask.asr.name,
        ));
      }),
    );

    _serviceStatusSubs.add(
      TtsService.instance.statusStream.listen((status) {
        _serviceStatusController.add(ServiceStatusEvent(
          serviceKey: ApiConfig.serviceLlmTts,
          state: _mapTtsServerState(status.state),
          port: status.port,
          message: status.message,
          modelId: status.modelId,
          modelType: ModelTask.tts.name,
        ));
      }),
    );
  }

  static ServiceState _mapAgentServerState(AgentServerState s) {
    switch (s) {
      case AgentServerState.stopped:  return ServiceState.stopped;
      case AgentServerState.starting: return ServiceState.starting;
      case AgentServerState.running:  return ServiceState.running;
      case AgentServerState.error:    return ServiceState.error;
    }
  }

  static ServiceState _mapOpentoolDaemonState(OpentoolDaemonState s) {
    switch (s) {
      case OpentoolDaemonState.stopped:  return ServiceState.stopped;
      case OpentoolDaemonState.starting: return ServiceState.starting;
      case OpentoolDaemonState.running:  return ServiceState.running;
      case OpentoolDaemonState.error:    return ServiceState.error;
    }
  }

  static ServiceState _mapEmbeddingServiceState(EmbeddingServiceState s) {
    switch (s) {
      case EmbeddingServiceState.stopped:  return ServiceState.stopped;
      case EmbeddingServiceState.starting: return ServiceState.starting;
      case EmbeddingServiceState.running:  return ServiceState.running;
      case EmbeddingServiceState.error:    return ServiceState.error;
    }
  }

  static String? _llamaModelTypeToServiceKey(ModelTask? type) {
    if (type == null) return null;
    switch (type) {
      case ModelTask.chat:      return ApiConfig.serviceLlmChat;
      case ModelTask.embedding: return ApiConfig.serviceLlmEmbedding;
      case ModelTask.tts:       return ApiConfig.serviceLlmTts;
      case ModelTask.asr:       return ApiConfig.serviceLlmAsr;
      case ModelTask.decision:  return ApiConfig.serviceLlmDecision;
    }
  }

  static ServiceState _mapLlamaServerState(LlamaServerState s) {
    switch (s) {
      case LlamaServerState.stopped:  return ServiceState.stopped;
      case LlamaServerState.starting: return ServiceState.starting;
      case LlamaServerState.running:  return ServiceState.running;
      case LlamaServerState.error:    return ServiceState.error;
    }
  }

  static ServiceState _mapWhisperServerState(WhisperServerState s) {
    switch (s) {
      case WhisperServerState.stopped:  return ServiceState.stopped;
      case WhisperServerState.starting: return ServiceState.starting;
      case WhisperServerState.running:  return ServiceState.running;
      case WhisperServerState.error:    return ServiceState.error;
    }
  }

  static ServiceState _mapTtsServerState(TtsServerState s) {
    switch (s) {
      case TtsServerState.stopped:  return ServiceState.stopped;
      case TtsServerState.starting: return ServiceState.starting;
      case TtsServerState.running:  return ServiceState.running;
      case TtsServerState.error:    return ServiceState.error;
    }
  }

  /// 释放服务状态流资源
  void dispose() {
    for (final sub in _serviceStatusSubs) {
      sub.cancel();
    }
    _serviceStatusSubs.clear();
    _serviceStatusController.close();
  }

  /// 服务键到 ModelTask 的映射
  static const Map<String, ModelTask> _serviceKeyToModelType = {
    'llm_chat': ModelTask.chat,
    'llm_embedding': ModelTask.embedding,
    'llm_tts': ModelTask.tts,
    'llm_asr': ModelTask.asr,
    'llm_decision': ModelTask.decision,
  };

  /// 通过 hash id 反查运行中的本地模型端口
  ///
  /// 遍历所有运行实例，用 (type, internalId) 重新计算 hash 并匹配，
  /// 保证与 getLlmModelList 中的 id 生成规则一致
  int? _getPortByHashId(LlamaService llamaService, String hashId) {
    for (final instance in llamaService.runningInstances) {
      final internalId = instance.currentModelId;
      if (internalId == null) continue;
      if (_generateModelHashId(instance.modelType.name, internalId) == hashId) {
        return instance.currentPort;
      }
    }
    return null;
  }

  /// 基于模型类型和内部 id 生成确定性 hash id（SHA-256 前 12 位 hex）
  String _generateModelHashId(String type, String modelId) {
    final input = '$type:$modelId';
    final bytes = utf8.encode(input);
    final digest = sha256.convert(bytes);
    return digest.toString().substring(0, 12);
  }

  @override
  String get liteagentBaseUrl {
    final port = AgentServerService.instance.currentPort;
    return 'http://127.0.0.1:$port/api/v1';
  }

  @override
  Future<int?> getServicePort(String serviceKey, {String? modelId}) async {
    switch (serviceKey) {
      case ApiConfig.serviceLiteagent:
        return AgentServerService.defaultPort;

      case ApiConfig.serviceOpentool:
        return OpentoolDaemonService.defaultPort;

      case ApiConfig.serviceEmbeddings:
        if (EmbeddingService.instance.isRunning) {
          return EmbeddingService.instance.embeddingPort;
        }
        return null;

      case ApiConfig.serviceLlmAsr:
        if (WhisperService.instance.isRunning) {
          return WhisperService.instance.currentPort;
        }
        continue llamaFallback;

      case ApiConfig.serviceLlmTts:
        final ttsInstances = TtsService.instance.runningInstances;
        if (ttsInstances.isNotEmpty) {
          if (modelId != null && modelId.isNotEmpty) {
            final matched = ttsInstances
                .where((i) =>
                    i.currentModelId != null &&
                    _generateModelHashId('textToSpeech', i.currentModelId!) ==
                        modelId)
                .firstOrNull;
            if (matched != null) return matched.currentPort;
          }
          return ttsInstances.first.currentPort;
        }
        return null;

      llamaFallback:
      case ApiConfig.serviceLlmChat:
      case ApiConfig.serviceLlmEmbedding:
      case ApiConfig.serviceLlmDecision:
        final modelType = _serviceKeyToModelType[serviceKey];
        if (modelType == null) return null;

        final llamaService = LlamaService.instance;

        if (modelId != null && modelId.isNotEmpty) {
          final port = _getPortByHashId(llamaService, modelId);
          if (port != null) return port;
        }

        final instances = llamaService.getRunningInstancesByType(modelType);
        return instances.isNotEmpty ? instances.first.currentPort : null;

      default:
        return null;
    }
  }

  @override
  Future<List<AppInfo>> getAppInfoList() => _appCatalog.getAppInfoList();

  @override
  Future<List<LlmModelInfo>> getLlmModelList() async {
    final modelList = <LlmModelInfo>[];
    final modelRepository = ModelRepository.instance;

    // 获取所有内置模型信息（用于查找模型详情）
    final builtinModels = await modelRepository.getBuiltinModels();
    final importedModelsMeta = await modelRepository.getImportedModelsMeta();
    final ctxSizes = await modelRepository.getAllModelContextSizes();

    // 获取 LlamaService 的所有运行实例
    final llamaInstances = LlamaService.instance.runningInstances;
    for (final instance in llamaInstances) {
      final modelId = instance.currentModelId;
      if (modelId == null) continue;

      // 尝试从内置模型中查找详细信息
      final builtinModel =
          builtinModels.where((m) => m.id == modelId).firstOrNull;
      final importedMeta = importedModelsMeta[modelId];

      final ctxSize = ctxSizes[modelId];
      if (builtinModel != null) {
        final task = builtinModel.task;
        final vision =
            builtinModel.inputModalities.contains(Modality.image) ||
            builtinModel.inputModalities.contains(Modality.video);
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(
              _legacyTypeFor(task, vision), builtinModel.id),
          name: builtinModel.name,
          alias: '',
          // 本地模型统一通过 llama.cpp server OpenAI 兼容端点，adapter 应为 openai
          provider: ModelProvider.openai,
          description: builtinModel.description,
          parameters: builtinModel.parameters,
          paramsB: builtinModel.paramsB,
          quantization: builtinModel.quantization,
          sizeGB: builtinModel.sizeGB,
          minRAMGB: builtinModel.minRAMGB,
          downloadUrl: builtinModel.downloadUrl,
          tags: const [],
          repoId: builtinModel.repoId ?? '',
          type: _legacyTypeFor(task, vision),
          contextWindowSize: ctxSize,
          maxOutputTokens: localMaxOutputTokens(
            task: task,
            configured: builtinModel.maxOutputTokens,
            contextSize: ctxSize,
            reasoning: builtinModel.capabilities.reasoning,
          ),
          task: task.name,
          inputModalities: _modalityValues(builtinModel.inputModalities),
          outputModalities: _modalityValues(builtinModel.outputModalities),
          vision: vision,
          stream: builtinModel.capabilities.stream,
          toolCall: builtinModel.capabilities.toolCall,
          reasoning: builtinModel.capabilities.reasoning,
        ));
      } else if (importedMeta != null) {
        final task = importedMeta.task;
        final vision = importedMeta.inputModalities.contains(Modality.image) ||
            importedMeta.inputModalities.contains(Modality.video);
        final legacyType = _legacyTypeFor(task, vision);
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(legacyType, modelId),
          name: modelId,
          alias: importedMeta.alias,
          // 本地导入模型同样通过 llama.cpp server OpenAI 兼容端点
          provider: ModelProvider.openai,
          description: 'imported ${task.name} model',
          parameters: '',
          paramsB: 0,
          quantization: '',
          sizeGB: importedMeta.sizeBytes / (1024 * 1024 * 1024),
          minRAMGB: 0,
          downloadUrl: '',
          tags: [legacyType],
          repoId: '',
          type: legacyType,
          contextWindowSize: ctxSize,
          maxOutputTokens: localMaxOutputTokens(
            task: task,
            contextSize: ctxSize,
            reasoning: importedMeta.capabilities.reasoning,
          ),
          task: task.name,
          inputModalities: importedMeta.inputModalities.isNotEmpty
              ? _modalityValues(importedMeta.inputModalities)
              : _defaultInputs(task, vision: vision),
          outputModalities: importedMeta.outputModalities.isNotEmpty
              ? _modalityValues(importedMeta.outputModalities)
              : _defaultOutputs(task),
          vision: vision,
          stream: importedMeta.capabilities.stream,
          toolCall: importedMeta.capabilities.toolCall,
          reasoning: importedMeta.capabilities.reasoning,
        ));
      } else {
        final task = instance.modelType;
        final legacyType = _legacyTypeFor(task, false);
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(legacyType, modelId),
          name: instance.currentModelAlias ?? modelId,
          alias: instance.currentModelAlias ?? '',
          provider: ModelProvider.openai,
          description: '${task.name} model',
          parameters: '',
          paramsB: 0,
          quantization: '',
          sizeGB: 0,
          minRAMGB: 0,
          downloadUrl: '',
          tags: [legacyType],
          repoId: '',
          type: legacyType,
          contextWindowSize: ctxSize,
          // 未知模型没有能力信息，按普通（非推理）模型推算。
          maxOutputTokens: localMaxOutputTokens(task: task, contextSize: ctxSize),
          task: task.name,
          inputModalities: _defaultInputs(task),
          outputModalities: _defaultOutputs(task),
        ));
      }
    }

    // 获取 WhisperService 的运行状态
    final whisperService = WhisperService.instance;
    if (whisperService.isRunning) {
      final modelId = whisperService.runningModelId;
      if (modelId != null) {
        // 尝试从内置模型中查找 Whisper 模型详情
        final builtinModel =
            builtinModels.where((m) => m.id == modelId).firstOrNull;
        final importedMeta = importedModelsMeta[modelId];

        final whisperCtxSize = ctxSizes[modelId];
        const asrLegacyType = 'audioTextToText';
        if (builtinModel != null) {
          modelList.add(LlmModelInfo(
            id: _generateModelHashId(asrLegacyType, builtinModel.id),
            name: builtinModel.name,
            alias: '',
            provider: ModelProvider.openai,
            description: builtinModel.description,
            parameters: builtinModel.parameters,
            paramsB: builtinModel.paramsB,
            quantization: builtinModel.quantization,
            sizeGB: builtinModel.sizeGB,
            minRAMGB: builtinModel.minRAMGB,
            downloadUrl: builtinModel.downloadUrl,
            tags: const [],
            repoId: builtinModel.repoId ?? '',
            type: asrLegacyType,
            contextWindowSize: whisperCtxSize,
            task: ModelTask.asr.name,
            inputModalities: _modalityValues(builtinModel.inputModalities),
            outputModalities: _modalityValues(builtinModel.outputModalities),
            stream: builtinModel.capabilities.stream,
            toolCall: builtinModel.capabilities.toolCall,
            reasoning: builtinModel.capabilities.reasoning,
          ));
        } else if (importedMeta != null) {
          modelList.add(LlmModelInfo(
            id: _generateModelHashId(asrLegacyType, modelId),
            name: modelId,
            alias: importedMeta.alias,
            provider: ModelProvider.openai,
            description: 'imported audio text to text model',
            parameters: '',
            paramsB: 0,
            quantization: '',
            sizeGB: importedMeta.sizeBytes / (1024 * 1024 * 1024),
            minRAMGB: 0,
            downloadUrl: '',
            tags: const [asrLegacyType],
            repoId: '',
            type: asrLegacyType,
            contextWindowSize: whisperCtxSize,
            task: ModelTask.asr.name,
            inputModalities: importedMeta.inputModalities.isNotEmpty
                ? _modalityValues(importedMeta.inputModalities)
                : _defaultInputs(ModelTask.asr),
            outputModalities: importedMeta.outputModalities.isNotEmpty
                ? _modalityValues(importedMeta.outputModalities)
                : _defaultOutputs(ModelTask.asr),
            stream: importedMeta.capabilities.stream,
            toolCall: importedMeta.capabilities.toolCall,
            reasoning: importedMeta.capabilities.reasoning,
          ));
        } else {
          modelList.add(LlmModelInfo(
            id: _generateModelHashId(asrLegacyType, modelId),
            name: modelId,
            alias: '',
            provider: ModelProvider.openai,
            description: 'audio text to text model',
            parameters: '',
            paramsB: 0,
            quantization: '',
            sizeGB: 0,
            minRAMGB: 0,
            downloadUrl: '',
            tags: const [asrLegacyType],
            repoId: '',
            type: asrLegacyType,
            contextWindowSize: whisperCtxSize,
            task: ModelTask.asr.name,
            inputModalities: _defaultInputs(ModelTask.asr),
            outputModalities: _defaultOutputs(ModelTask.asr),
          ));
        }
      }
    }

    // 获取 TtsService 的所有运行实例
    final ttsInstances = TtsService.instance.runningInstances;
    for (final ttsInstance in ttsInstances) {
      final modelId = ttsInstance.currentModelId;
      if (modelId == null) continue;

      final builtinModel =
          builtinModels.where((m) => m.id == modelId).firstOrNull;
      final importedMeta = importedModelsMeta[modelId];

      const ttsLegacyType = 'textToSpeech';
      if (builtinModel != null) {
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(ttsLegacyType, builtinModel.id),
          name: builtinModel.name,
          alias: '',
          provider: ModelProvider.openai,
          description: builtinModel.description,
          parameters: builtinModel.parameters,
          paramsB: builtinModel.paramsB,
          quantization: builtinModel.quantization,
          sizeGB: builtinModel.sizeGB,
          minRAMGB: builtinModel.minRAMGB,
          downloadUrl: builtinModel.downloadUrl,
          tags: const [],
          repoId: builtinModel.repoId ?? '',
          type: ttsLegacyType,
          task: ModelTask.tts.name,
          inputModalities: _modalityValues(builtinModel.inputModalities),
          outputModalities: _modalityValues(builtinModel.outputModalities),
          stream: builtinModel.capabilities.stream,
          toolCall: builtinModel.capabilities.toolCall,
          reasoning: builtinModel.capabilities.reasoning,
        ));
      } else if (importedMeta != null) {
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(ttsLegacyType, modelId),
          name: modelId,
          alias: importedMeta.alias,
          provider: ModelProvider.openai,
          description: 'imported text to speech model',
          parameters: '',
          paramsB: 0,
          quantization: '',
          sizeGB: importedMeta.sizeBytes / (1024 * 1024 * 1024),
          minRAMGB: 0,
          downloadUrl: '',
          tags: const [ttsLegacyType],
          repoId: '',
          type: ttsLegacyType,
          task: ModelTask.tts.name,
          inputModalities: importedMeta.inputModalities.isNotEmpty
              ? _modalityValues(importedMeta.inputModalities)
              : _defaultInputs(ModelTask.tts),
          outputModalities: importedMeta.outputModalities.isNotEmpty
              ? _modalityValues(importedMeta.outputModalities)
              : _defaultOutputs(ModelTask.tts),
          stream: importedMeta.capabilities.stream,
          toolCall: importedMeta.capabilities.toolCall,
          reasoning: importedMeta.capabilities.reasoning,
        ));
      } else {
        modelList.add(LlmModelInfo(
          id: _generateModelHashId(ttsLegacyType, modelId),
          name: modelId,
          alias: '',
          provider: ModelProvider.openai,
          description: 'text to speech model',
          parameters: '',
          paramsB: 0,
          quantization: '',
          sizeGB: 0,
          minRAMGB: 0,
          downloadUrl: '',
          tags: const [ttsLegacyType],
          repoId: '',
          type: ttsLegacyType,
          task: ModelTask.tts.name,
          inputModalities: _defaultInputs(ModelTask.tts),
          outputModalities: _defaultOutputs(ModelTask.tts),
        ));
      }
    }

    // 追加远端模型（平台 + 自定义），来源：ModelStore（Hive 持久化 + 宿主同步）
    final store = ModelStore.instance;
    for (final remote in store.platformRemoteModels.where((m) => !m.isDisabled)) {
      modelList.add(_remoteRecordToLlmModelInfo(remote, isCustom: false));
    }
    for (final remote in store.customRemoteModels.where((m) => !m.isDisabled)) {
      modelList.add(_remoteRecordToLlmModelInfo(remote, isCustom: true));
    }

    // 追加第三方应用注册的模型
    for (final appModel in store.availableAppModels.where((m) => !m.isDisabled)) {
      modelList.add(_appRecordToLlmModelInfo(appModel));
    }

    // 组装期兜底去重：id 相同时第一方优先于应用模型，同层先出现者保留。
    // 正常情况下不会触发（应用模型 hashid 由 bundleId + name 生成，与第一方 id 重复
    // 的概率极低），触发说明 id 与其他模型冲突，需要提示而不是静默吞掉。
    final deduped = dedupeModelsById(modelList);
    for (final conflict in deduped.conflicts) {
      final key = '${conflict.id}|${conflict.dropped.source.name}|'
          '${conflict.dropped.name}';
      if (_loggedIdConflicts.add(key)) {
        _logger.warning(
          '模型 id 冲突：id="${conflict.id}" 已被 '
          '${conflict.kept.source.name} 模型 "${conflict.kept.name}" 使用，'
          '${conflict.dropped.source.name} 模型 "${conflict.dropped.name}" '
          '被忽略',
        );
      }
    }
    return deduped.models;
  }

  /// 已记录过的 id 冲突，避免每次刷新模型列表都重复告警。
  final Set<String> _loggedIdConflicts = <String>{};

  /// 当前所有对外输出 id 的集合，包含已禁用的平台 / 自定义 / 应用模型。
  ///
  /// 用于创建自定义模型时避免 id 与其他类别冲突：已禁用的模型随时可能被重新启用，
  /// 因此它们的 id 也要算作"已占用"。
  Future<Set<String>> collectModelIds() async {
    final ids = <String>{};
    for (final model in await getLlmModelList()) {
      ids.add(model.id);
    }
    final store = ModelStore.instance;
    for (final remote in store.platformRemoteModels) {
      ids.add(_remoteRecordToLlmModelInfo(remote, isCustom: false).id);
    }
    for (final remote in store.customRemoteModels) {
      ids.add(_remoteRecordToLlmModelInfo(remote, isCustom: true).id);
    }
    for (final app in store.appModels) {
      ids.add(app.id);
    }
    return ids;
  }

  LlmModelInfo _remoteRecordToLlmModelInfo(
    RemoteModelRecord remote, {
    required bool isCustom,
  }) {
    final vision = remote.inputModalities.contains(Modality.image) ||
        remote.inputModalities.contains(Modality.video);
    final legacyType = _legacyTypeFor(remote.task, vision);
    return LlmModelInfo(
      id: isCustom ? remote.id : _generateModelHashId(legacyType, remote.id),
      name: remote.name,
      alias: remote.alias,
      provider: ModelProvider.adapter(remote.provider),
      description: remote.description,
      parameters: '',
      paramsB: 0,
      quantization: '',
      sizeGB: 0,
      minRAMGB: 0,
      downloadUrl: '',
      tags: const ['remote'],
      repoId: '',
      type: legacyType,
      contextWindowSize: remote.contextSize,
      maxOutputTokens: remote.maxOutputTokens,
      baseUrl: remote.baseUrl,
      apiKey: remote.apiKey,
      isCustom: isCustom,
      task: remote.task.name,
      inputModalities: _modalityValues(remote.inputModalities),
      outputModalities: _modalityValues(remote.outputModalities),
      vision: vision,
      stream: remote.capabilities.stream,
      toolCall: remote.capabilities.toolCall,
      reasoning: remote.capabilities.reasoning,
    );
  }

  LlmModelInfo _appRecordToLlmModelInfo(AppModelRecord app) {
    final vision = app.inputModalities.contains(Modality.image) ||
        app.inputModalities.contains(Modality.video);
    final legacyType = _legacyTypeFor(app.task, vision);
    return LlmModelInfo(
      // 对外 id 就是网关注册时生成的 hashid。
      id: app.id,
      name: app.name,
      alias: app.alias,
      provider: ModelProvider.adapter(app.provider),
      description: app.description,
      parameters: '',
      paramsB: 0,
      quantization: '',
      sizeGB: 0,
      minRAMGB: 0,
      downloadUrl: '',
      tags: const ['app'],
      repoId: '',
      type: legacyType,
      contextWindowSize: app.contextSize,
      maxOutputTokens: app.maxOutputTokens,
      baseUrl: app.baseUrl,
      apiKey: app.apiKey,
      isCustom: false,
      isAppModel: true,
      appBundleId: app.appBundleId,
      // 旧版本记录可能没有 appName；回退为 bundleId，保证使用端的应用分组一定有可展示名称。
      appName: app.appName.trim().isNotEmpty ? app.appName : app.appBundleId,
      task: app.task.name,
      inputModalities: _modalityValues(app.inputModalities),
      outputModalities: _modalityValues(app.outputModalities),
      vision: vision,
      stream: app.capabilities.stream,
      toolCall: app.capabilities.toolCall,
      reasoning: app.capabilities.reasoning,
    );
  }

  // ===========================================================================
  // AppModelStore implementation
  // ===========================================================================

  @override
  List<AppModelData> get appModels {
    final store = ModelStore.instance;
    return store.appModels.map((m) => AppModelData(
      id: m.id,
      name: m.name,
      alias: m.alias,
      description: m.description,
      task: m.task.name,
      provider: m.provider,
      inputModalities: _modalityValues(m.inputModalities),
      outputModalities: _modalityValues(m.outputModalities),
      stream: m.capabilities.stream,
      toolCall: m.capabilities.toolCall,
      reasoning: m.capabilities.reasoning,
      baseUrl: m.baseUrl,
      apiKey: m.apiKey,
      contextSize: m.contextSize,
      maxOutputTokens: m.maxOutputTokens,
      isDisabled: m.isDisabled,
      appBundleId: m.appBundleId,
      appName: m.appName,
    )).toList();
  }

  @override
  Future<void> addAppModel(AppModelData model) async {
    await ModelStore.instance.addAppModel(_appModelDataToRecord(model));
  }

  /// [id] 是模型的 hashid（见 [AppModelData.id]）。
  @override
  Future<bool> updateAppModel(String id, AppModelData model) async {
    return ModelStore.instance.updateAppModel(id, _appModelDataToRecord(model));
  }

  /// [id] 是模型的 hashid。
  @override
  Future<bool> deleteAppModel(String id) async {
    return ModelStore.instance.deleteAppModel(id);
  }

  /// [id] 是模型的 hashid。
  @override
  Future<bool> toggleAppModelDisabled(String id) async {
    return ModelStore.instance.toggleAppModelDisabled(id);
  }

  @override
  Future<int> removeAppModelsByBundleId(String bundleId) async {
    return ModelStore.instance.removeAppModelsByBundleId(bundleId);
  }

  AppModelRecord _appModelDataToRecord(AppModelData data) {
    ModelTask task = ModelTask.chat;
    for (final t in ModelTask.values) {
      if (t.name == data.task) {
        task = t;
        break;
      }
    }

    // 调用方未给出（或全部无法识别）时，按任务类型派生默认模态，
    // 而不是一律回退到 text：decision 输出 decisions、asr 输入 audio、
    // tts 输出 audio。
    List<Modality> parseModalities(List<String> wire, List<String> fallback) {
      List<Modality> parse(List<String> values) => values
          .map(Modality.fromString)
          .whereType<Modality>()
          .toList(growable: false);

      final parsed = parse(wire);
      return parsed.isNotEmpty ? parsed : parse(fallback);
    }

    return AppModelRecord(
      id: data.id,
      name: data.name,
      alias: data.alias,
      description: data.description,
      task: task,
      provider: data.provider,
      inputModalities:
          parseModalities(data.inputModalities, _defaultInputs(task)),
      outputModalities:
          parseModalities(data.outputModalities, _defaultOutputs(task)),
      capabilities: ModelCapabilities(
        stream: data.stream,
        toolCall: data.toolCall,
        reasoning: data.reasoning,
      ),
      baseUrl: data.baseUrl,
      apiKey: data.apiKey,
      contextSize: data.contextSize,
      maxOutputTokens: data.maxOutputTokens,
      isDisabled: data.isDisabled,
      appBundleId: data.appBundleId,
      appName: data.appName,
    );
  }

  // ===========================================================================
  // LlmModelInfo schema helpers
  // ===========================================================================

  /// 把 [task] + [vision] 反向映射回 0.3.7 旧 `type` 字符串。
  static String _legacyTypeFor(ModelTask task, bool vision) {
    switch (task) {
      case ModelTask.embedding:
        return 'embedding';
      case ModelTask.asr:
        return 'audioTextToText';
      case ModelTask.tts:
        return 'textToSpeech';
      case ModelTask.decision:
        return 'decision';
      case ModelTask.chat:
        return vision ? 'imageTextToText' : 'textGeneration';
    }
  }

  static List<String> _modalityValues(List<Modality> ms) =>
      ms.map((m) => m.value).toList(growable: false);

  /// 当 modality 元数据缺失时按任务类型派生默认值。
  static List<String> _defaultInputs(ModelTask task, {bool vision = false}) {
    switch (task) {
      case ModelTask.chat:
        return vision ? const ['text', 'image'] : const ['text'];
      case ModelTask.embedding:
        return const ['text'];
      case ModelTask.asr:
        return const ['audio'];
      case ModelTask.tts:
        return const ['text'];
      case ModelTask.decision:
        return vision ? const ['text', 'image'] : const ['text'];
    }
  }

  static List<String> _defaultOutputs(ModelTask task) {
    switch (task) {
      case ModelTask.chat:
        return const ['text'];
      case ModelTask.embedding:
        return const ['text'];
      case ModelTask.asr:
        return const ['text'];
      case ModelTask.tts:
        return const ['audio'];
      case ModelTask.decision:
        return const ['decisions'];
    }
  }
}
