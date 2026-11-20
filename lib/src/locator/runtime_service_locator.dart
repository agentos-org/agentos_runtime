import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';

// agentos_api also exports ModelTask (task=chat/embedding/asr/tts), but the runtime's
// ModelTask also carries local information such as port allocation, so the ModelTask of the api package is hidden here.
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

/// AgentOS Runtime service locator
///
/// Implementation moved down from DesktopServiceLocator of the former agentos_desktop:
/// - service ports and status come from the services managed by the runtime;
/// - remote models come from [ModelStore] (replacing the former GetX ModelManagerController);
/// - the app list comes from [AppCatalogProvider] (desktop injects third-party apps, embedding is empty).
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

  /// App catalog provider (the host may replace it after initialization)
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

  /// The receive policy is held by the locator: the host may set the policy before the nearby transfer service is created,
  /// and the service is also destroyed/rebuilt along with the switch, so the policy must not be lost together with the service.
  /// The key is the bundleId; null corresponds to [_defaultReceivePolicyKey].
  static const String _defaultReceivePolicyKey = '_default';
  final Map<String, FileReceivePolicy> _receivePolicies = {};

  /// Stable proxy of the file transfer related event streams: the streams subscribers get do not become invalid when the service is rebuilt.
  final _pendingTransferProxy =
      StreamController<PendingTransferRequest>.broadcast();
  final _fileProgressProxy = StreamController<TransferSession>.broadcast();
  final _pairingProxy = StreamController<PendingPairingRequest>.broadcast();
  final List<StreamSubscription<dynamic>> _fileServicePipes = [];

  /// Current user profile (synchronous access for local queries).
  UserProfile? get userProfile => _userProfile;

  /// The Desktop host injects the current user information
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

  /// The Desktop host injects the avatar data provider callback.
  /// It is propagated dynamically to the running FileTransferService / TransferHttpServer,
  /// making sure it takes effect immediately after login.
  void setAvatarProvider(AvatarProvider? provider) {
    _avatarProvider = provider;
    _fileTransferService?.avatarProvider = provider;
  }

  /// The Desktop host injects the device fingerprint
  void setDeviceFingerprint(String fingerprint) {
    _deviceFingerprint = fingerprint;
  }

  /// The Desktop host injects the device display name
  void setDeviceDisplayName(String name) {
    _deviceDisplayName = name;
    _peerDiscoveryService?.updateDeviceName(name);
  }

  Future<void>? _nearbyReadyFuture;

  /// The Desktop host updates the nearby transfer switch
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

      // Restore the receive policy and attach the event proxy before the service starts listening, to avoid a window where the policy is unset (auto-receive).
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

  /// Apply the saved receive policy to the (newly created) file transfer service.
  void _applyReceivePolicies(FileTransferService service) {
    for (final entry in _receivePolicies.entries) {
      service.setReceivePolicy(
        entry.value,
        bundleId: entry.key == _defaultReceivePolicyKey ? null : entry.key,
      );
    }
  }

  /// Forward the service's event streams to the stable proxy streams held by the locator.
  void _attachFileServicePipes(FileTransferService service) {
    _fileServicePipes
      ..add(service.pendingTransferStream.listen(_pendingTransferProxy.add))
      ..add(service.progressStream.listen(_fileProgressProxy.add))
      ..add(service.pairingRequestStream.listen(_pairingProxy.add));
  }

  /// Deactivate the old file transfer service and disconnect its event pipeline.
  ///
  /// The pipeline is only disconnected after `stop()` completes: when stopping, the service emits
  /// cancelled events for sessions in progress, and these events still need to be forwarded to subscribers (notifications, history, etc.).
  void _retireFileTransferService(FileTransferService? service) {
    final pipes = List<StreamSubscription<dynamic>>.of(_fileServicePipes);
    _fileServicePipes.clear();

    Future<void> cancelPipes() async {
      // Let the queued events be delivered first.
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
  /// The streams are held by the locator, so subscriptions stay valid after the nearby transfer switch is toggled (service rebuilt).
  Stream<PendingTransferRequest>? get pendingTransferRequestStream =>
      _pendingTransferProxy.stream.map((req) {
        _autoRecordReceiveHistory(req);
        return req;
      });

  /// Pairing request event stream (likewise not invalidated by service rebuilds)
  Stream<PendingPairingRequest>? get pairingRequestStream =>
      _pairingProxy.stream;

  /// Send a pairing request to the given IP over HTTPS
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
    // Save first and then dispatch: the nearby transfer service may not have been created yet, or will be rebuilt later.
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
    // A rejected/timed-out request produces no receive session and therefore no terminal event: cancel the subscription promptly.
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

  /// Release the service status stream resources
  void dispose() {
    for (final sub in _serviceStatusSubs) {
      sub.cancel();
    }
    _serviceStatusSubs.clear();
    _serviceStatusController.close();
  }

  /// Mapping from service key to ModelTask
  static const Map<String, ModelTask> _serviceKeyToModelType = {
    'llm_chat': ModelTask.chat,
    'llm_embedding': ModelTask.embedding,
    'llm_tts': ModelTask.tts,
    'llm_asr': ModelTask.asr,
    'llm_decision': ModelTask.decision,
  };

  /// Look up the port of a running local model by hash id
  ///
  /// Iterate over all running instances, recompute the hash with (type, internalId) and match,
  /// to stay consistent with the id generation rule in getLlmModelList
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

  /// Generate a deterministic hash id from the model type and internal id (first 12 hex characters of SHA-256)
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

    // Get all built-in model information (used to look up model details)
    final builtinModels = await modelRepository.getBuiltinModels();
    final importedModelsMeta = await modelRepository.getImportedModelsMeta();
    final ctxSizes = await modelRepository.getAllModelContextSizes();

    // Get all running instances of LlamaService
    final llamaInstances = LlamaService.instance.runningInstances;
    for (final instance in llamaInstances) {
      final modelId = instance.currentModelId;
      if (modelId == null) continue;

      // Try to find detailed information from the built-in models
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
          // Local models all go through the llama.cpp server OpenAI-compatible endpoint, so the adapter should be openai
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
          // Locally imported models also go through the llama.cpp server OpenAI-compatible endpoint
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
          // An unknown model has no capability information, so it is inferred as an ordinary (non-reasoning) model.
          maxOutputTokens: localMaxOutputTokens(task: task, contextSize: ctxSize),
          task: task.name,
          inputModalities: _defaultInputs(task),
          outputModalities: _defaultOutputs(task),
        ));
      }
    }

    // Get the running state of WhisperService
    final whisperService = WhisperService.instance;
    if (whisperService.isRunning) {
      final modelId = whisperService.runningModelId;
      if (modelId != null) {
        // Try to find Whisper model details from the built-in models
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

    // Get all running instances of TtsService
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

    // Append remote models (platform + custom), sourced from ModelStore (Hive persistence + host sync)
    final store = ModelStore.instance;
    for (final remote in store.platformRemoteModels.where((m) => !m.isDisabled)) {
      modelList.add(_remoteRecordToLlmModelInfo(remote, isCustom: false));
    }
    for (final remote in store.customRemoteModels.where((m) => !m.isDisabled)) {
      modelList.add(_remoteRecordToLlmModelInfo(remote, isCustom: true));
    }

    // Append models registered by third-party apps
    for (final appModel in store.availableAppModels.where((m) => !m.isDisabled)) {
      modelList.add(_appRecordToLlmModelInfo(appModel));
    }

    // De-duplication safety net at assembly time: with the same id a first-party model wins over an app model, and within one tier the first to appear is kept.
    // It normally never triggers (an app model's hashid is generated from bundleId + name, and the chance of colliding with a first-party id
    // is extremely low); when it triggers the id conflicts with another model, which must be reported rather than swallowed silently.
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

  /// id conflicts already recorded, to avoid warning again on every model list refresh.
  final Set<String> _loggedIdConflicts = <String>{};

  /// The set of all ids currently output, including disabled platform / custom / app models.
  ///
  /// Used to avoid id conflicts with other categories when creating custom models: a disabled model may be re-enabled at any time,
  /// so their ids also count as "taken".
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
      // A benefit card model stays a platform model (same `source`, plain name / alias); the flat fields
      // tell which card it belongs to.
      isBenefitCard: remote.isBenefitCard,
      benefitCardId: remote.isBenefitCard ? remote.benefitCardId?.trim() : null,
      benefitCardName: remote.isBenefitCard ? remote.benefitCardName?.trim() : null,
      // Billing type is for system models only; a benefit card model is billed through its card.
      billingType: remote.isBenefitCard || isCustom ? null : remote.billingType,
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
      // The external id is the hashid generated when the gateway registered the model.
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
      // Records from old versions may have no appName; falls back to the bundleId, so the app grouping on the consumer side always has a displayable name.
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

  /// [id] is the hashid of the model (see [AppModelData.id]).
  @override
  Future<bool> updateAppModel(String id, AppModelData model) async {
    return ModelStore.instance.updateAppModel(id, _appModelDataToRecord(model));
  }

  /// [id] is the hashid of the model.
  @override
  Future<bool> deleteAppModel(String id) async {
    return ModelStore.instance.deleteAppModel(id);
  }

  /// [id] is the hashid of the model.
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

    // When the caller gives nothing (or none can be recognized), the default modalities are derived from the task type
    // instead of always falling back to text: decision outputs decisions, asr takes audio as input,
    // tts outputs audio.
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

  /// Map [task] + [vision] back to the legacy 0.3.7 `type` string.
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

  /// Derive default values by task type when the modality metadata is missing.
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
