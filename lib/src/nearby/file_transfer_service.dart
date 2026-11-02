import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:logging/logging.dart';
import 'package:unique_id_dart/unique_id_dart.dart';

import 'peer_discovery_service.dart';
import 'tls_certificate_manager.dart';
import 'transfer_http_server.dart';

/// 上传被取消时抛出的内部异常
class _TransferCancelledException implements Exception {
  @override
  String toString() => 'Transfer cancelled';
}

/// 发送会话的元信息，用于在取消时定位接收方。
class _SendSessionMeta {
  final String peerHost;
  final int peerPort;
  String? remoteSessionId;

  /// 对端可能使用的来源地址（连接目标地址 + 实际连接到的远端地址）。
  /// 用于校验"对端取消"通知确实来自本次传输的接收方。
  final Set<String> peerAddresses;

  _SendSessionMeta({required this.peerHost, required this.peerPort})
      : peerAddresses = {peerHost};
}

/// 接收会话的元信息，用于接收方主动取消时通知发送方。
class _ReceiveSessionMeta {
  final String senderHost;
  final int senderPort;

  const _ReceiveSessionMeta({
    required this.senderHost,
    required this.senderPort,
  });
}

/// File transfer service using LocalSend-compatible HTTPS protocol.
///
/// Manages file sending/receiving between AgentOS instances on the LAN.
/// Implements the full LocalSend v2 prepare-upload/upload flow over HTTPS
/// with self-signed certificate pinning.
class FileTransferService {
  static final Logger _logger = Logger('FileTransferService');

  final PeerDiscoveryService peerDiscoveryService;
  final TlsCertificateManager _certManager;
  AvatarProvider? _avatarProvider;
  String _saveBaseDir;

  TransferHttpServer? _httpServer;
  HttpClient? _httpClient;

  final Map<String, TransferSession> _activeSessions = {};
  final Map<String, _SendSessionMeta> _sendSessionMetas = {};
  final Map<String, _ReceiveSessionMeta> _receiveSessionMetas = {};
  final Set<String> _cancelledTransferIds = {};
  final _incomingController =
      StreamController<PendingTransferRequest>.broadcast();
  final _progressController = StreamController<TransferSession>.broadcast();
  final _pairingController =
      StreamController<PendingPairingRequest>.broadcast();

  final Map<String, FileReceivePolicy> _receivePolicies = {};
  final Set<String> _allowedBundleIds = {};

  bool _running = false;
  final int _port;

  FileTransferService({
    required this.peerDiscoveryService,
    required TlsCertificateManager certManager,
    required String saveBaseDir,
    AvatarProvider? avatarProvider,
    int port = 53417,
  })  : _certManager = certManager,
        _avatarProvider = avatarProvider,
        _saveBaseDir = saveBaseDir,
        _port = port;

  bool get isRunning => _running;
  int get serverPort => _httpServer?.port ?? 0;
  String get saveBaseDir => _saveBaseDir;

  /// 动态更新头像数据提供回调（登录/登出时调用）。
  set avatarProvider(AvatarProvider? provider) {
    _avatarProvider = provider;
    _httpServer?.avatarProvider = provider;
  }

  /// Update the save directory for received files.
  set saveBaseDir(String path) {
    _saveBaseDir = path;
    _httpServer?.saveBaseDir = path;
  }

  Stream<PendingTransferRequest> get pendingTransferStream =>
      _incomingController.stream;

  Stream<TransferSession> get progressStream => _progressController.stream;

  /// 配对请求事件流
  Stream<PendingPairingRequest> get pairingRequestStream =>
      _pairingController.stream;

  /// Set which bundleIds are allowed to receive files.
  void setAllowedBundleIds(Set<String> bundleIds) {
    _allowedBundleIds
      ..clear()
      ..addAll(bundleIds);
  }

  /// Set receive policy for a specific bundleId (or '_default' for fallback).
  void setReceivePolicy(FileReceivePolicy policy, {String? bundleId}) {
    _receivePolicies[bundleId ?? '_default'] = policy;
  }

  /// Get receive policy for a specific bundleId (falls back to '_default').
  FileReceivePolicy getReceivePolicy({String? bundleId}) {
    if (bundleId != null && _receivePolicies.containsKey(bundleId)) {
      return _receivePolicies[bundleId]!;
    }
    return _receivePolicies['_default'] ?? FileReceivePolicy.autoAccept;
  }

  /// Start the file transfer service (receiver server + sender client).
  Future<void> start() async {
    if (_running) return;
    _running = true;

    _httpClient = _certManager.createTrustAllClient();

    _httpServer = TransferHttpServer(
      certManager: _certManager,
      saveBaseDir: _saveBaseDir,
      avatarProvider: _avatarProvider,
      port: _port,
      onTransferRequest: _handleIncomingRequest,
      onPairingRequest: _handlePairingRequest,
      onFileReceived: _handleFileReceived,
      onProgress: _handleReceiveProgress,
      onTransferError: _handleTransferError,
      onSessionCancelled: _handleSessionCancelled,
      onSendSessionCancelled: _handleSendSessionCancelledByPeer,
    );

    try {
      await _httpServer!.start();
      _logger.info('FileTransferService started, server port: ${_httpServer!.port}');
    } catch (e) {
      _logger.severe('Failed to start transfer HTTP server: $e');
      _running = false;
      rethrow;
    }
  }

  /// Stop the file transfer service.
  Future<void> stop() async {
    if (!_running) return;
    _running = false;

    await _httpServer?.stop();
    _httpServer = null;
    _httpClient?.close(force: true);
    _httpClient = null;

    for (final session in _activeSessions.values) {
      if (session.state == TransferState.transferring ||
          session.state == TransferState.preparing) {
        session.cancelSource = TransferCancelSource.local;
        session.state = TransferState.cancelled;
        _progressController.add(session);
      }
    }
    _receiveSessionMetas.clear();

    _logger.info('FileTransferService stopped');
  }

  /// Send files to a target device.
  ///
  /// Implements the LocalSend v2 protocol:
  /// 1. POST /api/localsend/v2/prepare-upload with file metadata
  /// 2. Receive upload tokens for accepted files
  /// 3. POST /api/localsend/v2/upload for each file with its token
  ///
  /// [userId] is optional; when provided, the receiver stores files
  /// under ~/transfer/{userId}/ instead of ~/transfer/{deviceId}/.
  Future<TransferSession> sendFiles({
    required String targetDeviceId,
    required String bundleId,
    required List<TransferFileInfo> files,
    String? userId,
    String? targetBundleId,
    String? targetHost,
    int? targetPort,
  }) async {
    final transferId = 'tf-${uniqueId(shorter: true)}';

    final session = TransferSession(
      transferId: transferId,
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      userId: userId,
      targetBundleId: targetBundleId,
      files: files,
      state: TransferState.preparing,
    );

    _activeSessions[transferId] = session;
    _progressController.add(session);

    // When targetHost is provided, send directly without discoveredPeers lookup.
    PeerDevice? peer;
    if (targetHost != null) {
      peer = PeerDevice(
        deviceId: targetDeviceId,
        name: targetDeviceId,
        deviceName: '',
        deviceType: 'desktop',
        host: targetHost,
        port: targetPort ?? 53417,
        apps: const [],
      );
    } else {
      peer = peerDiscoveryService.discoveredPeers
          .where((p) => p.deviceId == targetDeviceId)
          .firstOrNull;
    }

    if (peer == null) {
      session.state = TransferState.failed;
      session.errorMessage = 'Target device not found';
      _progressController.add(session);
      return session;
    }

    try {
      await _executeSendProtocol(session, peer);
    } catch (e) {
      // 已被取消（本机或对端）的会话不应被后续的连接错误覆盖为失败。
      if (session.state != TransferState.cancelled) {
        session.state = TransferState.failed;
        session.errorMessage = e.toString();
        _progressController.add(session);
      }
      _cancelledTransferIds.remove(transferId);
      _sendSessionMetas.remove(transferId);
      _logger.warning('Transfer $transferId failed: $e');
    }

    return session;
  }

  /// Execute the full send protocol against a peer.
  Future<void> _executeSendProtocol(
      TransferSession session, PeerDevice peer) async {
    final client = _httpClient;
    if (client == null) {
      session.state = TransferState.failed;
      session.errorMessage = 'Service not running';
      _progressController.add(session);
      return;
    }

    final meta = _SendSessionMeta(peerHost: peer.host, peerPort: peer.port);
    _sendSessionMetas[session.transferId] = meta;

    // Assign file IDs for this transfer session
    final fileIdMap = <String, TransferFileInfo>{};
    for (final file in session.files) {
      final fid = 'f-${uniqueId(shorter: true)}';
      fileIdMap[fid] = file;
    }

    // Step 1: Prepare upload
    final prepareBody = jsonEncode({
      'info': {
        'alias': 'AgentOS',
        'version': '2.1',
        'deviceModel': Platform.localHostname,
        'deviceType': 'desktop',
        'fingerprint': _certManager.fingerprint,
        'port': serverPort,
        'protocol': 'https',
      },
      'files': {
        for (final entry in fileIdMap.entries)
          entry.key: {
            'id': entry.key,
            'fileName': entry.value.fileName,
            'size': entry.value.size,
            'fileType': entry.value.mimeType ?? 'application/octet-stream',
          },
      },
      if (session.bundleId.isNotEmpty) 'bundleId': session.bundleId,
      if (session.userId != null) 'userId': session.userId,
      if (session.targetBundleId != null) 'targetBundleId': session.targetBundleId,
    });

    final prepareUri = Uri.parse(
      'https://${peer.host}:${peer.port}/api/localsend/v2/prepare-upload',
    );

    _logger.info(
      'Sending prepare-upload to ${peer.name} at $prepareUri',
    );

    final prepareRequest = await client.postUrl(prepareUri);
    prepareRequest.headers.contentType = ContentType.json;
    prepareRequest.write(prepareBody);
    final prepareResponse = await prepareRequest.close();

    final responseBody =
        await utf8.decoder.bind(prepareResponse).join();

    if (prepareResponse.statusCode == HttpStatus.forbidden) {
      session.state = TransferState.failed;
      session.errorMessage = 'Transfer declined by receiver';
      _progressController.add(session);
      return;
    }

    if (prepareResponse.statusCode == HttpStatus.conflict) {
      session.state = TransferState.failed;
      session.errorMessage = 'Receiver is busy';
      _progressController.add(session);
      return;
    }

    if (prepareResponse.statusCode != HttpStatus.ok) {
      session.state = TransferState.failed;
      session.errorMessage =
          'Prepare-upload failed: ${prepareResponse.statusCode}';
      _progressController.add(session);
      return;
    }

    // Parse response
    final Map<String, dynamic> prepareResult;
    try {
      prepareResult = jsonDecode(responseBody) as Map<String, dynamic>;
    } catch (_) {
      session.state = TransferState.failed;
      session.errorMessage = 'Invalid prepare-upload response';
      _progressController.add(session);
      return;
    }

    final remoteSessionId = prepareResult['sessionId'] as String?;
    final fileTokens =
        (prepareResult['files'] as Map<String, dynamic>?)?.cast<String, String>() ??
            {};

    meta.remoteSessionId = remoteSessionId;
    final connectedAddress = prepareResponse.connectionInfo?.remoteAddress.address;
    if (connectedAddress != null) meta.peerAddresses.add(connectedAddress);

    if (remoteSessionId == null || fileTokens.isEmpty) {
      session.state = TransferState.completed;
      session.progress = 1.0;
      _progressController.add(session);
      _sendSessionMetas.remove(session.transferId);
      return;
    }

    // Step 2: Upload each file
    session.state = TransferState.transferring;
    for (final fi in session.files) {
      session.fileStates[fi.fileName] = FileTransferState.pending;
      session.fileProgress[fi.fileName] = 0.0;
    }
    _progressController.add(session);

    // Build byte-weighted progress: total bytes across all accepted files
    final acceptedFiles = <String, TransferFileInfo>{};
    int totalBytes = 0;
    for (final entry in fileTokens.entries) {
      final fi = fileIdMap[entry.key];
      if (fi != null) {
        acceptedFiles[entry.key] = fi;
        totalBytes += fi.size;
      }
    }
    int bytesDone = 0;

    for (final entry in fileTokens.entries) {
      final fileId = entry.key;
      final token = entry.value;

      if (session.state == TransferState.cancelled) break;

      final fileInfo = acceptedFiles[fileId];
      if (fileInfo == null) continue;

      session.fileStates[fileInfo.fileName] = FileTransferState.transferring;
      _progressController.add(session);

      final fileStartBytes = bytesDone;

      try {
        await _uploadFile(
          client: client,
          host: peer.host,
          port: peer.port,
          sessionId: remoteSessionId,
          fileId: fileId,
          token: token,
          fileInfo: fileInfo,
          transferId: session.transferId,
          onProgress: (fileProgress) {
            session.fileProgress[fileInfo.fileName] = fileProgress;
            if (totalBytes > 0) {
              final currentBytes = fileStartBytes + (fileInfo.size * fileProgress);
              session.progress = (currentBytes / totalBytes).clamp(0.0, 1.0);
            }
            _progressController.add(session);
          },
        );
        session.fileStates[fileInfo.fileName] = FileTransferState.completed;
        session.fileProgress[fileInfo.fileName] = 1.0;
        bytesDone += fileInfo.size;
        if (totalBytes > 0) {
          session.progress = (bytesDone / totalBytes).clamp(0.0, 1.0);
        }
        _progressController.add(session);
      } on _TransferCancelledException {
        _logger.info('Upload of ${fileInfo.fileName} interrupted by cancel');
        break;
      } catch (e) {
        // 取消（尤其是接收方取消）会让连接被断开，此时的网络错误不是"失败"。
        if (session.state == TransferState.cancelled ||
            _cancelledTransferIds.contains(session.transferId)) {
          _logger.info(
              'Upload of ${fileInfo.fileName} ended after cancel: $e');
          break;
        }
        _logger.warning('Failed to upload file ${fileInfo.fileName}: $e');
        session.fileStates[fileInfo.fileName] = FileTransferState.failed;
        session.state = TransferState.failed;
        session.errorMessage = 'Upload failed for ${fileInfo.fileName}: $e';
        _progressController.add(session);
        await _sendCancel(client, peer.host, peer.port, remoteSessionId);
        return;
      }
    }

    if (session.state == TransferState.cancelled) {
      // cancelTransfer() 可能已经发送了 cancel，但若 meta 已被移除则无需重复发送
      if (_sendSessionMetas.containsKey(session.transferId)) {
        await _sendCancel(client, peer.host, peer.port, remoteSessionId);
      }
    } else if (session.state == TransferState.transferring) {
      session.state = TransferState.completed;
      session.progress = 1.0;
      _progressController.add(session);
      _logger.info('Transfer ${session.transferId} completed successfully');
    }
    _cancelledTransferIds.remove(session.transferId);
    _sendSessionMetas.remove(session.transferId);
  }

  /// Upload a single file to the receiver.
  ///
  /// Uses [addStream] so that TCP back-pressure naturally pauses the file
  /// read when the kernel send buffer is full. This makes [onProgress]
  /// reflect actual network throughput instead of local disk-read speed.
  Future<void> _uploadFile({
    required HttpClient client,
    required String host,
    required int port,
    required String sessionId,
    required String fileId,
    required String token,
    required TransferFileInfo fileInfo,
    required void Function(double progress) onProgress,
    String? transferId,
  }) async {
    final uploadUri = Uri.parse(
      'https://$host:$port/api/localsend/v2/upload'
      '?sessionId=${Uri.encodeComponent(sessionId)}'
      '&fileId=${Uri.encodeComponent(fileId)}'
      '&token=${Uri.encodeComponent(token)}',
    );

    final request = await client.postUrl(uploadUri);
    request.headers.contentType = ContentType.binary;

    final file = File(fileInfo.filePath);
    final fileSize = await file.length();
    request.contentLength = fileSize;

    int bytesSent = 0;
    final progressStream = file.openRead().map((chunk) {
      if (transferId != null && _cancelledTransferIds.contains(transferId)) {
        throw _TransferCancelledException();
      }
      bytesSent += chunk.length;
      if (fileSize > 0) {
        onProgress((bytesSent / fileSize).clamp(0.0, 1.0));
      }
      return chunk;
    });

    await request.addStream(progressStream);
    final response = await request.close();
    onProgress(1.0);
    await response.drain<void>();

    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Upload failed with status ${response.statusCode}',
        uri: uploadUri,
      );
    }
  }

  /// Notify the receiver to cancel a session.
  Future<void> _sendCancel(HttpClient client, String host, int port, String sessionId) async {
    try {
      final cancelUri = Uri.parse(
        'https://$host:$port/api/localsend/v2/cancel',
      );
      final request = await client.postUrl(cancelUri);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'sessionId': sessionId}));
      final response = await request.close();
      await response.drain<void>();
      _logger.info('Sent cancel for session $sessionId');
    } catch (e) {
      _logger.fine('Failed to send cancel (non-critical): $e');
    }
  }

  /// Cancel an active transfer.
  ///
  /// 立即标记 session 为 cancelled，同时异步通知接收方取消该传输。
  Future<bool> cancelTransfer(String transferId) async {
    final session = _activeSessions[transferId];
    if (session == null) return false;
    if (session.state == TransferState.completed ||
        session.state == TransferState.cancelled) {
      return false;
    }
    _cancelledTransferIds.add(transferId);
    session.cancelSource = TransferCancelSource.local;
    session.state = TransferState.cancelled;
    _progressController.add(session);

    final meta = _sendSessionMetas.remove(transferId);
    if (meta != null && meta.remoteSessionId != null && _httpClient != null) {
      await _sendCancel(
          _httpClient!, meta.peerHost, meta.peerPort, meta.remoteSessionId!);
    }
    return true;
  }

  TransferSession? getSession(String transferId) =>
      _activeSessions[transferId];

  /// Cancel an active receive session (initiated by the receiver).
  ///
  /// Marks the local session as cancelled, notifies the progress stream,
  /// tells the sender the receiver cancelled, and then tears down the HTTP
  /// server session (aborting any in-flight upload and deleting the partial
  /// file).
  ///
  /// The sender is notified *before* the connection is dropped so that it can
  /// tell "the receiver cancelled" apart from a plain network failure.
  Future<bool> cancelReceiveSession(String sessionId) async {
    final session = _activeSessions[sessionId];
    if (session == null) return false;
    if (_isTerminal(session)) return false;

    session.cancelSource = TransferCancelSource.local;
    session.state = TransferState.cancelled;
    _progressController.add(session);

    final meta = _receiveSessionMetas.remove(sessionId);
    final client = _httpClient;
    if (meta != null && client != null) {
      await _sendCancel(client, meta.senderHost, meta.senderPort, sessionId)
          .timeout(const Duration(seconds: 2), onTimeout: () {});
    }

    _httpServer?.cancelActiveSession(sessionId);
    _logger.info('Receive session $sessionId cancelled by receiver');
    return true;
  }

  static bool _isTerminal(TransferSession session) =>
      session.state == TransferState.completed ||
      session.state == TransferState.failed ||
      session.state == TransferState.cancelled;

  /// 对端（接收方）通知取消了本机发起的发送。
  ///
  /// 将发送会话标记为 cancelled（来源为对端），并让发送循环在下一个数据块停止；
  /// 同时移除会话元信息，避免再向对端回传一次 cancel。
  void _handleSendSessionCancelledByPeer(
      String remoteSessionId, String remoteAddress) {
    String? transferId;
    _SendSessionMeta? meta;
    for (final entry in _sendSessionMetas.entries) {
      if (entry.value.remoteSessionId == remoteSessionId) {
        transferId = entry.key;
        meta = entry.value;
        break;
      }
    }
    if (transferId == null || meta == null) return;

    if (!meta.peerAddresses.contains(remoteAddress)) {
      _logger.warning(
        'Ignoring cancel for session $remoteSessionId from unexpected '
        'address $remoteAddress (expected ${meta.peerAddresses})',
      );
      return;
    }

    final session = _activeSessions[transferId];
    if (session == null || _isTerminal(session)) return;

    _cancelledTransferIds.add(transferId);
    _sendSessionMetas.remove(transferId);
    session.cancelSource = TransferCancelSource.peer;
    session.state = TransferState.cancelled;
    _progressController.add(session);
    _logger.info('Send session $transferId cancelled by receiver');
  }

  // --- Receive handlers ---

  Future<TransferDecision> _handleIncomingRequest(
      IncomingTransferRequest request) async {
    // Check bundle ID restrictions
    if (request.bundleId != null &&
        _allowedBundleIds.isNotEmpty &&
        !_allowedBundleIds.contains(request.bundleId)) {
      _logger.info(
        'Rejecting transfer from ${request.senderAlias}: '
        'bundleId ${request.bundleId} not allowed',
      );
      return TransferDecision.decline;
    }

    final fileEntries = request.files
        .map((f) => PendingFileEntry(fileId: f.fileId, fileName: f.fileName, size: f.size))
        .toList();
    final transferFiles = request.files
        .map((f) => TransferFileInfo(fileName: f.fileName, size: f.size, filePath: ''))
        .toList();

    TransferDecision _createReceiveSession() {
      _activeSessions[request.sessionId] = TransferSession(
        transferId: request.sessionId,
        state: TransferState.transferring,
        targetDeviceId: request.senderFingerprint,
        bundleId: request.bundleId ?? '',
        files: transferFiles,
      );
      _receiveSessionMetas[request.sessionId] = _ReceiveSessionMeta(
        senderHost: request.senderHost,
        senderPort: request.senderPort,
      );
      return TransferDecision.accept;
    }

    final effectivePolicy = getReceivePolicy(bundleId: request.targetBundleId);
    switch (effectivePolicy) {
      case FileReceivePolicy.autoAccept:
        _incomingController.add(PendingTransferRequest(
          sessionId: request.sessionId,
          senderAlias: request.senderAlias,
          senderDeviceId: request.senderFingerprint,
          senderHost: request.senderHost,
          files: fileEntries,
          autoAccepted: true,
          senderBundleId: request.bundleId,
          senderUserId: request.userId,
          targetBundleId: request.targetBundleId,
        ));
        return _createReceiveSession();

      case FileReceivePolicy.requireConfirm:
        final completer = Completer<TransferDecision>();
        _incomingController.add(PendingTransferRequest(
          sessionId: request.sessionId,
          senderAlias: request.senderAlias,
          senderDeviceId: request.senderFingerprint,
          senderHost: request.senderHost,
          files: fileEntries,
          autoAccepted: false,
          senderBundleId: request.bundleId,
          senderUserId: request.userId,
          targetBundleId: request.targetBundleId,
          decisionCompleter: completer,
        ));
        final decision = await completer.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () {
            // 让 PendingTransferRequest.accepted 也随之结束（视为拒绝）。
            if (!completer.isCompleted) {
              completer.complete(TransferDecision.decline);
            }
            return TransferDecision.decline;
          },
        );
        if (decision == TransferDecision.accept) {
          _createReceiveSession();
        }
        return decision;
    }
  }

  void _handleFileReceived(String sessionId, String fileId, String path) {
    _logger.info('File received in session $sessionId: $path');
    final session = _activeSessions[sessionId];
    // 已取消/已结束的会话不再被迟到的完成事件改写。
    if (session != null && !_isTerminal(session)) {
      session.fileStates[fileId] = FileTransferState.completed;
      session.fileProgress[fileId] = 1.0;
      final total = session.files.length;
      final done = session.fileStates.values
          .where((s) => s == FileTransferState.completed)
          .length;
      if (done >= total) {
        session.state = TransferState.completed;
        session.progress = 1.0;
        _receiveSessionMetas.remove(sessionId);
      }
      _progressController.add(session);
    }
  }

  void _handleReceiveProgress(
      String sessionId, String fileId, double progress) {
    final session = _activeSessions[sessionId];
    if (session == null) return;
    // 已取消/已结束的会话不再被迟到的进度事件改回"传输中"。
    if (_isTerminal(session)) return;
    session.fileProgress[fileId] = progress;
    session.fileStates[fileId] = FileTransferState.transferring;
    session.state = TransferState.transferring;
    final total = session.files.length;
    if (total > 0) {
      final sum = session.fileProgress.values.fold(0.0, (a, b) => a + b);
      session.progress = (sum / total).clamp(0.0, 1.0);
    }
    _progressController.add(session);
  }

  void _handleTransferError(String sessionId, String error) {
    _logger.warning('Transfer error in session $sessionId: $error');
  }

  /// 接收方收到发送方的 cancel 请求时，将本地接收会话标记为 cancelled。
  void _handleSessionCancelled(String sessionId) {
    final session = _activeSessions[sessionId];
    if (session == null) return;
    if (session.state == TransferState.completed ||
        session.state == TransferState.cancelled) {
      return;
    }
    session.cancelSource = TransferCancelSource.peer;
    session.state = TransferState.cancelled;
    _receiveSessionMetas.remove(sessionId);
    _progressController.add(session);
    _logger.info('Receive session $sessionId cancelled by sender');
  }

  /// 处理配对请求：通过事件流通知上层 UI，等待用户决策
  Future<bool> _handlePairingRequest(PairingRequest request) async {
    final completer = Completer<bool>();
    final pending = PendingPairingRequest(
      request: request,
      accept: () {
        if (!completer.isCompleted) completer.complete(true);
      },
      decline: () {
        if (!completer.isCompleted) completer.complete(false);
      },
    );
    _pairingController.add(pending);
    return completer.future;
  }

  /// 更新本机设备信息（配对响应中返回给请求方）
  void setLocalDeviceInfo({
    required String fingerprint,
    required String alias,
    required String deviceModel,
    String? avatarUrl,
  }) {
    _httpServer?.setLocalDeviceInfo(
      fingerprint: fingerprint,
      alias: alias,
      deviceModel: deviceModel,
      avatarUrl: avatarUrl,
    );
  }

  void dispose() {
    stop();
    _incomingController.close();
    _progressController.close();
    _pairingController.close();
  }
}

/// Pending incoming file transfer request awaiting user decision.
class PendingTransferRequest {
  final String sessionId;
  final String senderAlias;
  final String senderDeviceId;
  final String senderHost;
  final List<PendingFileEntry> files;
  final bool autoAccepted;
  final String? senderBundleId;
  final String? senderUserId;
  final String? targetBundleId;
  final Completer<TransferDecision>? decisionCompleter;

  PendingTransferRequest({
    required this.sessionId,
    required this.senderAlias,
    required this.senderDeviceId,
    required this.senderHost,
    required this.files,
    this.autoAccepted = false,
    this.senderBundleId,
    this.senderUserId,
    this.targetBundleId,
    this.decisionCompleter,
  });

  /// Whether this is an app-to-app transfer (sender has a userId or has a target app).
  bool get isAppToApp =>
      (senderUserId != null && senderUserId!.isNotEmpty) ||
      (targetBundleId != null && targetBundleId!.isNotEmpty);

  /// Accept the transfer (call from UI when policy is prompt).
  ///
  /// Idempotent: calls after a decision was made (or the request timed out)
  /// are ignored.
  void accept() => _decide(TransferDecision.accept);

  /// Decline the transfer (call from UI when policy is prompt).
  ///
  /// Idempotent: calls after a decision was made (or the request timed out)
  /// are ignored.
  void decline() => _decide(TransferDecision.decline);

  void _decide(TransferDecision decision) {
    final completer = decisionCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(decision);
    }
  }

  /// Completes with `true` once the transfer is accepted, `false` when it is
  /// declined or times out. Auto-accepted requests resolve to `true` right away.
  Future<bool> get accepted {
    final completer = decisionCompleter;
    if (completer == null) return Future<bool>.value(true);
    return completer.future.then((d) => d == TransferDecision.accept);
  }
}

class PendingFileEntry {
  final String fileId;
  final String fileName;
  final int size;

  const PendingFileEntry({
    required this.fileId,
    required this.fileName,
    required this.size,
  });
}
