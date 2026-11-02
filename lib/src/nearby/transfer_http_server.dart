import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'tls_certificate_manager.dart';

/// Incoming file transfer request metadata.
class IncomingTransferRequest {
  final String sessionId;
  final String senderAlias;
  final String senderFingerprint;
  final String senderHost;
  final int senderPort;
  final List<IncomingFileInfo> files;
  final String? bundleId;
  final String? userId;
  final String? targetBundleId;

  const IncomingTransferRequest({
    required this.sessionId,
    required this.senderAlias,
    required this.senderFingerprint,
    required this.senderHost,
    required this.senderPort,
    required this.files,
    this.bundleId,
    this.userId,
    this.targetBundleId,
  });
}

class IncomingFileInfo {
  final String fileId;
  final String fileName;
  final int size;
  final String? fileType;
  final String? sha256;

  const IncomingFileInfo({
    required this.fileId,
    required this.fileName,
    required this.size,
    this.fileType,
    this.sha256,
  });
}

/// Decision on whether to accept or decline an incoming transfer.
enum TransferDecision { accept, decline, busy }

/// Callback for handling incoming transfer requests.
/// Return accepted file IDs mapped to tokens, or null to decline.
typedef TransferRequestHandler = Future<TransferDecision> Function(
  IncomingTransferRequest request,
);

/// 头像数据提供回调：返回头像的二进制数据和 MIME 类型。
/// 返回 null 表示当前用户没有头像。
typedef AvatarProvider = Future<({List<int> bytes, String mimeType})?> Function();

/// 配对请求信息
class PairingRequest {
  final String fingerprint;
  final String alias;
  final String deviceModel;
  final String host;
  final int port;
  final String? avatarUrl;

  const PairingRequest({
    required this.fingerprint,
    required this.alias,
    required this.deviceModel,
    required this.host,
    required this.port,
    this.avatarUrl,
  });

  Map<String, dynamic> toJson() => {
    'fingerprint': fingerprint,
    'alias': alias,
    'deviceModel': deviceModel,
    'host': host,
    'port': port,
    if (avatarUrl != null) 'avatarUrl': avatarUrl,
  };

  factory PairingRequest.fromJson(Map<String, dynamic> json) => PairingRequest(
    fingerprint: json['fingerprint'] as String? ?? '',
    alias: json['alias'] as String? ?? '',
    deviceModel: json['deviceModel'] as String? ?? '',
    host: json['host'] as String? ?? '',
    port: json['port'] as int? ?? 53417,
    avatarUrl: json['avatarUrl'] as String?,
  );
}

/// 待处理的配对请求（附带 accept/decline 回调）
class PendingPairingRequest {
  final PairingRequest request;
  final void Function() accept;
  final void Function() decline;

  const PendingPairingRequest({
    required this.request,
    required this.accept,
    required this.decline,
  });
}

/// 配对请求回调：上层处理配对请求并返回是否同意
typedef PairingRequestHandler = Future<bool> Function(PairingRequest request);

/// 进行中的单个文件上传（接收侧）。
///
/// 持有请求体订阅，使得会话被取消/清理时可以真正中止数据接收，
/// 而不是等待发送方把剩余内容全部发完。
class _ActiveUpload {
  StreamSubscription<List<int>>? subscription;
  bool aborted = false;
  DateTime lastActivity = DateTime.now();

  /// 在请求体读完、出错或被中止时完成。
  final Completer<void> done = Completer<void>();

  /// 中止上传：停止读取请求体并唤醒等待者。可重复调用。
  void abort() {
    if (aborted) return;
    aborted = true;
    final sub = subscription;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    if (!done.isCompleted) done.complete();
  }
}

/// HTTPS server that implements the LocalSend v2 file transfer protocol.
///
/// Listens for prepare-upload and upload requests from peer AgentOS devices.
/// Also serves a `/api/localsend/v2/avatar` endpoint for peer-to-peer avatar
/// retrieval, bypassing cross-server authentication issues.
class TransferHttpServer {
  static final Logger _logger = Logger('TransferHttpServer');

  final TlsCertificateManager _certManager;
  final TransferRequestHandler _onTransferRequest;
  PairingRequestHandler? _onPairingRequest;
  AvatarProvider? _avatarProvider;
  final void Function(String sessionId, String fileId, String path)?
      _onFileReceived;
  final void Function(String sessionId, String fileId, double progress)?
      _onProgress;
  final void Function(String sessionId, String error)? _onTransferError;
  final void Function(String sessionId)? _onSessionCancelled;

  /// 收到不属于本机接收会话的取消通知时回调。
  ///
  /// 典型场景：本机是发送方，对端（接收方）取消了正在进行的传输，
  /// 参数为对端使用的 sessionId 与对端地址。
  final void Function(String sessionId, String remoteAddress)?
      _onSendSessionCancelled;

  HttpServer? _server;
  int _port;

  // Active session state
  String? _activeSessionId;
  String? _activeSessionSenderIp;
  final Map<String, String> _fileTokens = {}; // fileId -> token
  final Map<String, IncomingFileInfo> _sessionFiles = {}; // fileId -> info
  final Set<_ActiveUpload> _activeUploads = {};
  Timer? _sessionTimeoutTimer;
  static const _sessionTimeout = Duration(minutes: 5);

  bool get isRunning => _server != null;
  int get port => _port;

  set saveBaseDir(String path) => _saveBaseDir = path;

  /// 动态更新头像数据提供回调（登录/登出时调用）。
  set avatarProvider(AvatarProvider? provider) {
    _avatarProvider = provider;
    _avatarCache = null;
    _avatarCacheTime = null;
  }

  /// 动态更新配对请求处理回调。
  set pairingRequestHandler(PairingRequestHandler? handler) {
    _onPairingRequest = handler;
  }

  String _saveBaseDir;

  // 头像缓存，避免每次请求都重新获取
  ({List<int> bytes, String mimeType})? _avatarCache;
  DateTime? _avatarCacheTime;
  static const _avatarCacheDuration = Duration(minutes: 5);

  TransferHttpServer({
    required TlsCertificateManager certManager,
    required TransferRequestHandler onTransferRequest,
    required String saveBaseDir,
    AvatarProvider? avatarProvider,
    PairingRequestHandler? onPairingRequest,
    void Function(String sessionId, String fileId, String path)? onFileReceived,
    void Function(String sessionId, String fileId, double progress)? onProgress,
    void Function(String sessionId, String error)? onTransferError,
    void Function(String sessionId)? onSessionCancelled,
    void Function(String sessionId, String remoteAddress)?
        onSendSessionCancelled,
    int port = 53417,
  })  : _certManager = certManager,
        _onTransferRequest = onTransferRequest,
        _onPairingRequest = onPairingRequest,
        _avatarProvider = avatarProvider,
        _saveBaseDir = saveBaseDir,
        _onFileReceived = onFileReceived,
        _onProgress = onProgress,
        _onTransferError = onTransferError,
        _onSessionCancelled = onSessionCancelled,
        _onSendSessionCancelled = onSendSessionCancelled,
        _port = port;

  Future<void> start() async {
    if (_server != null) return;

    final ctx = _certManager.getServerSecurityContext();
    if (ctx == null) {
      _logger.severe('TLS证书不可用，无法启动传输服务');
      throw StateError('TLS certificate not available');
    }

    try {
      _server = await HttpServer.bindSecure(
        InternetAddress.anyIPv4,
        _port,
        ctx,
        shared: true,
      );
      _port = _server!.port;
      _server!.listen(_handleRequest);
      _logger.info('Transfer HTTPS server started on port $_port');
    } catch (e) {
      _logger.severe('Failed to start transfer HTTPS server: $e');
      rethrow;
    }
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _cleanupSession();
    _logger.info('Transfer HTTPS server stopped');
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final path = request.uri.path;

    try {
      if (path == '/api/localsend/v2/prepare-upload' &&
          request.method == 'POST') {
        await _handlePrepareUpload(request);
      } else if (path == '/api/localsend/v2/upload' &&
          request.method == 'POST') {
        await _handleUpload(request);
      } else if (path == '/api/localsend/v2/cancel' &&
          request.method == 'POST') {
        await _handleCancel(request);
      } else if (path == '/api/localsend/v2/avatar' &&
          request.method == 'GET') {
        await _handleAvatar(request);
      } else if (path == '/api/localsend/v2/pair-request' &&
          request.method == 'POST') {
        await _handlePairRequest(request);
      } else {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    } catch (e) {
      _logger.warning('Error handling ${request.method} $path: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 处理头像请求，返回当前用户的头像图片数据。
  /// 附近设备可通过此端点直接获取头像，无需跨服务器认证。
  Future<void> _handleAvatar(HttpRequest request) async {
    if (_avatarProvider == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    try {
      // 检查缓存是否有效
      final now = DateTime.now();
      if (_avatarCache != null &&
          _avatarCacheTime != null &&
          now.difference(_avatarCacheTime!) < _avatarCacheDuration) {
        final cached = _avatarCache!;
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.parse(cached.mimeType);
        request.response.headers.set('Cache-Control', 'public, max-age=300');
        request.response.add(cached.bytes);
        await request.response.close();
        return;
      }

      final result = await _avatarProvider!();
      if (result == null) {
        _avatarCache = null;
        _avatarCacheTime = null;
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      // 更新缓存
      _avatarCache = result;
      _avatarCacheTime = now;

      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType.parse(result.mimeType);
      request.response.headers.set('Cache-Control', 'public, max-age=300');
      request.response.add(result.bytes);
      await request.response.close();
    } catch (e) {
      _logger.warning('头像请求处理失败: $e');
      request.response.statusCode = HttpStatus.internalServerError;
      await request.response.close();
    }
  }

  Future<void> _handlePrepareUpload(HttpRequest request) async {
    // If there's already an active session, respond 409 Conflict
    if (_activeSessionId != null) {
      request.response.statusCode = HttpStatus.conflict;
      await request.response.close();
      return;
    }

    final body = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> payload;
    try {
      payload = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }

    final info = payload['info'] as Map<String, dynamic>? ?? {};
    final files = payload['files'] as Map<String, dynamic>? ?? {};
    final bundleId = payload['bundleId'] as String?;
    final userId = payload['userId'] as String?;
    final targetBundleId = payload['targetBundleId'] as String?;

    final sessionId = _generateSessionId();
    final senderHost = request.connectionInfo?.remoteAddress.address ?? 'unknown';
    final senderPort = info['port'] as int? ?? 53417;

    final incomingFiles = <IncomingFileInfo>[];
    for (final entry in files.entries) {
      final fileData = entry.value as Map<String, dynamic>;
      incomingFiles.add(IncomingFileInfo(
        fileId: entry.key,
        fileName: _sanitizeFileName(fileData['fileName'] as String? ?? 'unknown'),
        size: fileData['size'] as int? ?? 0,
        fileType: fileData['fileType'] as String?,
        sha256: fileData['sha256'] as String?,
      ));
    }

    final incomingRequest = IncomingTransferRequest(
      sessionId: sessionId,
      senderAlias: info['alias'] as String? ?? 'Unknown',
      senderFingerprint: info['fingerprint'] as String? ?? '',
      senderHost: senderHost,
      senderPort: senderPort,
      files: incomingFiles,
      bundleId: bundleId,
      userId: userId,
      targetBundleId: targetBundleId,
    );

    // Ask the handler whether to accept
    final decision = await _onTransferRequest(incomingRequest);

    switch (decision) {
      case TransferDecision.accept:
        _activeSessionId = sessionId;
        _activeSessionSenderIp = senderHost;
        _resetSessionTimeout();

        // Generate tokens for each file
        final fileTokenMap = <String, String>{};
        for (final file in incomingFiles) {
          final token = _generateToken();
          fileTokenMap[file.fileId] = token;
          _fileTokens[file.fileId] = token;
          _sessionFiles[file.fileId] = file;
        }

        final response = {
          'sessionId': sessionId,
          'files': fileTokenMap,
        };

        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(response));
        await request.response.close();

      case TransferDecision.decline:
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();

      case TransferDecision.busy:
        request.response.statusCode = HttpStatus.conflict;
        await request.response.close();
    }
  }

  Future<void> _handleUpload(HttpRequest request) async {
    final params = request.uri.queryParameters;
    final sessionId = params['sessionId'];
    final fileId = params['fileId'];
    final token = params['token'];

    if (sessionId == null || fileId == null || token == null) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }

    // Verify session
    if (sessionId != _activeSessionId) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.write('Invalid session');
      await request.response.close();
      return;
    }

    // Verify sender IP
    final senderIp = request.connectionInfo?.remoteAddress.address;
    if (senderIp != _activeSessionSenderIp) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.write('IP mismatch');
      await request.response.close();
      return;
    }

    // Verify token
    final expectedToken = _fileTokens[fileId];
    if (expectedToken == null || expectedToken != token) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.write('Invalid token');
      await request.response.close();
      return;
    }

    // Get file info
    final fileInfo = _sessionFiles[fileId];
    if (fileInfo == null) {
      request.response.statusCode = HttpStatus.badRequest;
      request.response.write('Unknown file');
      await request.response.close();
      return;
    }

    _resetSessionTimeout();

    // 登记进行中的上传：会话被取消/清理时可据此真正中止接收。
    final upload = _ActiveUpload();
    _activeUploads.add(upload);

    String? savePath;
    IOSink? sink;
    // 文件已完整落盘并上报之后，后续（例如回写响应时对端已断开）的异常不能再删除该文件。
    var received = false;

    // Save file to sandbox directory
    try {
      savePath = await _getSavePath(sessionId, fileInfo.fileName);
      final file = File(savePath);
      await file.parent.create(recursive: true);

      // 准备保存路径期间会话可能已被取消/清理，此时不应再开始写入。
      if (upload.aborted || _activeSessionId != sessionId) {
        _activeUploads.remove(upload);
        await _respondGone(request);
        return;
      }

      final openedSink = file.openWrite();
      sink = openedSink;
      int bytesReceived = 0;
      final totalSize = fileInfo.size;

      upload.subscription = request.listen(
        (chunk) {
          if (upload.aborted) return;
          upload.lastActivity = DateTime.now();
          openedSink.add(chunk);
          bytesReceived += chunk.length;
          if (totalSize > 0) {
            final progress = bytesReceived / totalSize;
            _onProgress?.call(sessionId, fileId, progress.clamp(0.0, 1.0));
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!upload.done.isCompleted) {
            upload.done.completeError(error, stackTrace);
          }
        },
        onDone: () {
          if (!upload.done.isCompleted) upload.done.complete();
        },
        cancelOnError: true,
      );

      await upload.done.future;

      if (!upload.aborted) {
        await sink.flush();
        await sink.close();
      }

      // 读取期间（或落盘期间）会话被取消：丢弃残留文件，不再上报任何进度/完成。
      if (upload.aborted) {
        _activeUploads.remove(upload);
        await _discardPartialFile(sink, savePath);
        _logger.info('Upload aborted: ${fileInfo.fileName}');
        await _respondGone(request);
        return;
      }
      _activeUploads.remove(upload);

      received = true;
      _onFileReceived?.call(sessionId, fileId, savePath);

      request.response.statusCode = HttpStatus.ok;
      await request.response.close();

      _logger.info('File received: ${fileInfo.fileName} ($bytesReceived bytes)');

      // Check if all files received
      _fileTokens.remove(fileId);
      if (_fileTokens.isEmpty) {
        _cleanupSession();
      }
    } catch (e) {
      _activeUploads.remove(upload);
      upload.abort();

      if (received) {
        // 文件已完整保存，仅回写响应失败（对端已断开）：保留文件并照常收尾会话。
        _logger.info('File ${fileInfo.fileName} saved, but responding failed: $e');
        _fileTokens.remove(fileId);
        if (_fileTokens.isEmpty) {
          _cleanupSession();
        }
        return;
      }

      await _discardPartialFile(sink, savePath);

      // 已被取消/清理的会话不再上报错误（状态已由取消流程决定）。
      if (sessionId != _activeSessionId) {
        _logger.info('Upload of ${fileInfo.fileName} ended after session was closed: $e');
        await _respondGone(request);
        return;
      }

      _logger.warning('Error saving file ${fileInfo.fileName}: $e');
      _onTransferError?.call(sessionId, 'Failed to save ${fileInfo.fileName}: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.write('Save failed: $e');
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 尽力返回 410 Gone（连接可能已被对端断开，忽略所有错误）。
  Future<void> _respondGone(HttpRequest request) async {
    try {
      request.response.statusCode = HttpStatus.gone;
      request.response.write('Transfer cancelled');
      await request.response.close();
    } catch (_) {}
  }

  /// 关闭写入流并删除未完成的文件（忽略所有错误）。
  Future<void> _discardPartialFile(IOSink? sink, String? path) async {
    try {
      await sink?.close();
    } catch (_) {}
    if (path == null) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _handleCancel(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    Map<String, dynamic>? payload;
    try {
      payload = jsonDecode(body) as Map<String, dynamic>?;
    } catch (_) {}

    final sessionId = payload?['sessionId'] as String? ??
        request.uri.queryParameters['sessionId'];

    if (sessionId != null && sessionId == _activeSessionId) {
      _onTransferError?.call(sessionId, 'Transfer cancelled by sender');
      _onSessionCancelled?.call(sessionId);
      _cleanupSession();
    } else if (sessionId != null) {
      // 不是本机的接收会话：可能是对端（接收方）取消了本机发起的发送。
      final remoteAddress = request.connectionInfo?.remoteAddress.address ?? '';
      _onSendSessionCancelled?.call(sessionId, remoteAddress);
    }

    request.response.statusCode = HttpStatus.ok;
    await request.response.close();
  }

  void _resetSessionTimeout() {
    _sessionTimeoutTimer?.cancel();
    _sessionTimeoutTimer = Timer(_sessionTimeout, () {
      if (_activeSessionId == null) return;

      // 长时间的大文件上传不应被会话超时打断：只要仍有上传在持续收到数据就续期。
      final now = DateTime.now();
      final hasLiveUpload = _activeUploads.any(
        (u) => !u.aborted && now.difference(u.lastActivity) < _sessionTimeout,
      );
      if (hasLiveUpload) {
        _resetSessionTimeout();
        return;
      }

      _logger.warning('Session $_activeSessionId timed out after ${_sessionTimeout.inMinutes}m, cleaning up');
      _onTransferError?.call(_activeSessionId!, 'Session timed out');
      _cleanupSession();
    });
  }

  void _cleanupSession() {
    _sessionTimeoutTimer?.cancel();
    _sessionTimeoutTimer = null;
    _activeSessionId = null;
    _activeSessionSenderIp = null;
    _fileTokens.clear();
    _sessionFiles.clear();

    // 中止仍在进行的上传，避免会话结束后数据仍被继续接收并写盘。
    final uploads = List<_ActiveUpload>.of(_activeUploads);
    _activeUploads.clear();
    for (final upload in uploads) {
      upload.abort();
    }
  }

  /// 取消指定的接收会话（由接收方主动触发）。
  /// 清理服务器侧的活跃 session，使后续发送方的上传请求因找不到 session 而失败。
  bool cancelActiveSession(String sessionId) {
    if (_activeSessionId == sessionId) {
      _cleanupSession();
      return true;
    }
    return false;
  }

  Future<String> _getSavePath(String sessionId, String fileName) async {
    final candidate = p.join(_saveBaseDir, fileName);
    final parentDir = Directory(p.dirname(candidate));
    if (!await parentDir.exists()) {
      await parentDir.create(recursive: true);
    }

    if (!await File(candidate).exists()) return candidate;

    // macOS-style rename on the leaf name only: "file 2.txt", ...
    final leafBase = p.basenameWithoutExtension(candidate);
    final ext = p.extension(candidate);
    final dir = p.dirname(candidate);
    var counter = 2;
    var renamed = p.join(dir, '$leafBase $counter$ext');
    while (await File(renamed).exists()) {
      counter++;
      renamed = p.join(dir, '$leafBase $counter$ext');
    }
    return renamed;
  }

  /// Sanitize file path to prevent path traversal while preserving directory
  /// structure. Each segment is cleaned individually; `..` and backslash are
  /// rejected, but forward-slash separators are kept so folder hierarchy
  /// survives the transfer.
  String _sanitizeFileName(String name) {
    final normalized = name.replaceAll('\\', '/');
    final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
    final clean = <String>[];
    for (var seg in segments) {
      seg = seg.replaceAll('..', '_');
      while (seg.startsWith('.')) {
        seg = seg.substring(1);
      }
      if (seg.isEmpty) seg = '_';
      clean.add(seg);
    }
    if (clean.isEmpty) return 'unnamed_file';
    return clean.join('/');
  }

  String _generateSessionId() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final random = (now * 31 + 17) & 0xFFFFFFFF;
    return 'session-${now.toRadixString(36)}-${random.toRadixString(36)}';
  }

  String _generateToken() {
    final random = DateTime.now().microsecondsSinceEpoch;
    final r2 = (random * 7 + 13) & 0xFFFFFFFF;
    return '${random.toRadixString(36)}${r2.toRadixString(36)}';
  }

  /// 处理配对请求：解析对方设备信息，询问用户是否同意配对。
  Future<void> _handlePairRequest(HttpRequest request) async {
    if (_onPairingRequest == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    final body = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> payload;
    try {
      payload = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }

    final senderHost = request.connectionInfo?.remoteAddress.address ?? '';
    final pairingRequest = PairingRequest(
      fingerprint: payload['fingerprint'] as String? ?? '',
      alias: payload['alias'] as String? ?? '',
      deviceModel: payload['deviceModel'] as String? ?? '',
      host: senderHost,
      port: payload['port'] as int? ?? 53417,
      avatarUrl: payload['avatarUrl'] as String?,
    );

    _logger.info('Received pairing request from ${pairingRequest.alias} (${pairingRequest.host})');

    try {
      final accepted = await _onPairingRequest!(pairingRequest)
          .timeout(const Duration(seconds: 30), onTimeout: () => false);

      final responseBody = <String, dynamic>{'accepted': accepted};
      if (accepted) {
        // 返回本机设备信息给请求方
        responseBody['fingerprint'] = _localFingerprint;
        responseBody['alias'] = _localAlias;
        responseBody['deviceModel'] = _localDeviceModel;
        responseBody['port'] = _port;
        if (_localAvatarUrl != null) {
          responseBody['avatarUrl'] = _localAvatarUrl;
        }
      }

      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(responseBody));
      await request.response.close();
    } catch (e) {
      _logger.warning('Pairing request handling failed: $e');
      request.response.statusCode = HttpStatus.requestTimeout;
      await request.response.close();
    }
  }

  // 本机设备信息（由上层设置）
  String _localFingerprint = '';
  String _localAlias = '';
  String _localDeviceModel = '';
  String? _localAvatarUrl;

  /// 更新本机设备信息（用于配对响应）
  void setLocalDeviceInfo({
    required String fingerprint,
    required String alias,
    required String deviceModel,
    String? avatarUrl,
  }) {
    _localFingerprint = fingerprint;
    _localAlias = alias;
    _localDeviceModel = deviceModel;
    _localAvatarUrl = avatarUrl;
  }
}
