import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../host/runtime_host.dart';
import '../../logging/app_logger.dart';
import '../process_registry.dart';
import 'service_log_file.dart';

/// Harness sidecar status
enum HarnessServerState { stopped, starting, running, error }

/// Harness sidecar status information
class HarnessServerStatus {
  const HarnessServerStatus({
    required this.state,
    required this.message,
    this.port,
    this.pid,
  });

  final HarnessServerState state;
  final String message;
  final int? port;
  final int? pid;
}

/// Harness sidecar start result
class HarnessServerStartResult {
  const HarnessServerStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });

  final bool success;
  final String? error;
  final int? port;
  final int? pid;
}

class _HarnessBundle {
  const _HarnessBundle({required this.binaryPath, required this.rootPath});

  final String binaryPath;
  final String rootPath;
}

/// AgentOS-managed HarnessKit runtime.
///
/// AgentOS owns one host-wide Harness process and database. The built-in
/// Harness and AppKit-registered Apps are routed to it by the Gateway; App
/// backends never implement the HarnessKit HTTP contract. The sidecar binds
/// loopback only.
class HarnessServerService {
  static HarnessServerService? _instance;
  static HarnessServerService get instance =>
      _instance ??= HarnessServerService._();

  HarnessServerService._();

  static final Logger _logger = AppLogger.harnessServer;
  static const int defaultPort = 9538;
  static const String defaultBundleId = 'com.litevar.agentosHarness';

  /// Sub-directory / file prefix of the sidecar log under the service log root.
  static const String logName = 'harness_server';
  static final String _sharedAppOpenToolBrokerToken =
      _createInternalBearerToken();

  final String _internalBearerToken = _createInternalBearerToken();
  final _statusController = StreamController<HarnessServerStatus>.broadcast();

  Process? _serverProcess;
  Future<void>? _processExitCleanup;
  bool _isRunning = false;
  bool _disposed = false;
  int _currentPort = defaultPort;

  /// Sidecar token used when the Gateway proxies Harness.
  ///
  /// This token is used for host-to-sidecar communication and is not returned
  /// by AppKit or the public SDK.
  String get internalBearerToken => _internalBearerToken;

  /// Process-only credential used by the host App OpenTool bridge.
  String get appOpenToolBrokerToken => _sharedAppOpenToolBrokerToken;

  Stream<HarnessServerStatus> get statusStream => _statusController.stream;

  bool get isRunning => _isRunning;

  int get currentPort => _currentPort;

  int? get pid => _serverProcess?.pid;

  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// Start the Harness sidecar.
  ///
  /// When the port is occupied by another process it fails directly and does not actively kill unknown processes; this way the optional Harness
  /// integration does not affect the host or the services of other apps.
  ///
  /// Everything the sidecar writes to stdout/stderr, plus the host's own
  /// lifecycle lines, is mirrored to `<service log dir>/harness_server_<date>.log`
  /// (see [logName]) next to the liteagent and opentool service logs.
  Future<HarnessServerStartResult> startServer({
    int? port,
    required int gatewayPort,
    String? nodeBin,
    String? adminApiUrl,
    bool toolkitEnabled = true,
  }) async {
    if (_disposed) {
      return const HarnessServerStartResult(
        success: false,
        error: 'HarnessServerService 已释放',
      );
    }
    if (_isRunning || _serverProcess != null) {
      await stopServer();
    }

    _currentPort = port ?? defaultPort;
    // Opened before anything can fail so that startup problems (missing
    // bundle, occupied port) also land in the service log folder. On success
    // the process exit handler owns closing it.
    final logFile = await _openServiceLog();
    try {
      final result = await _launchServer(
        gatewayPort: gatewayPort,
        nodeBin: nodeBin,
        adminApiUrl: adminApiUrl,
        toolkitEnabled: toolkitEnabled,
        logFile: logFile,
      );
      if (!result.success) {
        logFile?.writeLine(
          'Harness server failed to start: ${result.error}',
          stream: 'host',
        );
        await logFile?.close();
      }
      return result;
    } catch (error) {
      logFile?.writeLine(
        'Harness server failed to start: $error',
        stream: 'host',
      );
      await logFile?.close();
      rethrow;
    }
  }

  Future<HarnessServerStartResult> _launchServer({
    required int gatewayPort,
    required String? nodeBin,
    required String? adminApiUrl,
    required bool toolkitEnabled,
    required ServiceLogFile? logFile,
  }) async {
    final bundle = await _findBundle();
    if (bundle == null) {
      const error = 'Harness server bundle not found';
      _logger.warning(error);
      _emitStatus(
        const HarnessServerStatus(
          state: HarnessServerState.error,
          message: error,
        ),
      );
      return const HarnessServerStartResult(success: false, error: error);
    }

    if (!await File(bundle.binaryPath).exists()) {
      final error =
          'Harness server binary does not exist: ${bundle.binaryPath}';
      _logger.warning(error);
      return HarnessServerStartResult(success: false, error: error);
    }

    if (!await _isPortAvailable(_currentPort)) {
      final error = 'Harness server port $_currentPort is already in use';
      _logger.warning(error);
      _emitStatus(
        HarnessServerStatus(
          state: HarnessServerState.error,
          message: error,
          port: _currentPort,
        ),
      );
      return HarnessServerStartResult(success: false, error: error);
    }

    _emitStatus(
      HarnessServerStatus(
        state: HarnessServerState.starting,
        message: 'Starting Harness server',
        port: _currentPort,
      ),
    );

    final dataDir = path.join(_resolveDataRoot(), 'harness');
    await Directory(dataDir).create(recursive: true);

    if (!Platform.isWindows) {
      await _ensureExecutable(bundle.binaryPath);
      if (Platform.isMacOS) {
        // Release archives may retain quarantine metadata on the native
        // sqlite library shipped alongside the Dart CLI bundle.
        await Process.run('xattr', ['-cr', bundle.rootPath]);
      }
    }

    final remotePortText = Platform.environment['HARNESS_REMOTE_PORT'];
    String? localBearerFile;
    if (remotePortText != null) {
      final remotePort = int.tryParse(remotePortText);
      if (remotePort == null ||
          remotePort < 1 ||
          remotePort > 65535 ||
          remotePort == _currentPort ||
          !await _isPortAvailable(remotePort)) {
        throw StateError('Harness remote port is invalid or occupied');
      }
      if (!await File(path.join(bundle.rootPath, 'ui', 'index.html'))
          .exists()) {
        throw StateError('Harness shared WebUI is missing from the bundle');
      }
      final socketPath = Platform.environment['HARNESS_REMOTE_SOCKET'];
      if (socketPath == null || !path.isAbsolute(socketPath)) {
        throw StateError('Harness remote socket is not configured');
      }
      // Only remove a crashed process's socket after excluding a live owner.
      if (await FileSystemEntity.type(socketPath) !=
          FileSystemEntityType.notFound) {
        Socket? existing;
        try {
          existing = await Socket.connect(
            InternetAddress(socketPath, type: InternetAddressType.unix),
            0,
            timeout: const Duration(seconds: 2),
          );
        } on SocketException catch (error) {
          if (error.osError?.errorCode != 111 &&
              error.osError?.errorCode != 61) {
            rethrow;
          }
        }
        if (existing != null) {
          existing.destroy();
          throw StateError('Harness registration socket is already in use');
        }
        await File(socketPath).delete();
      }
      final tokenFile = File(path.join(dataDir, 'local-bearer.key'));
      await tokenFile.create();
      final permission = await Process.run('chmod', ['0600', tokenFile.path]);
      if (permission.exitCode != 0) {
        throw StateError('Cannot secure Harness local token');
      }
      await tokenFile.writeAsString(_internalBearerToken, flush: true);
      localBearerFile = tokenFile.path;
    }

    final environment = <String, String>{
      'HARNESS_HOST': '127.0.0.1',
      'HARNESS_PORT': '$_currentPort',
      'HARNESS_BACKEND': 'agentos',
      'HARNESS_TOOLKIT_ENABLED': toolkitEnabled ? 'true' : 'false',
      'HARNESS_WORKER_ID': 'agentos:$defaultBundleId',
      'HARNESS_STATIC_ROOT': remotePortText == null
          ? ''
          : path.join(bundle.rootPath, 'ui'),
      if (remotePortText != null) 'HARNESS_STATIC_PREFIX': '/apps/harness/',
      if (localBearerFile != null) 'HARNESS_BEARER_TOKEN_FILE': localBearerFile,
      // ModelKit decision requests are independent of the optional ToolKit
      // integration and always use the AgentOS gateway.
      'AGENTOS_API_URL': 'http://127.0.0.1:$gatewayPort',
      // The Harness registers its own AppKit token with this Gateway.
      'AGENTOS_BEARER_TOKEN': '',
      'AGENTOS_BUNDLE_ID': defaultBundleId,
      'OPENAI_BASE_URL': 'http://127.0.0.1:$gatewayPort/modelkit/chat/v1',
      'HARNESS_BEARER_TOKEN': _internalBearerToken,
      if (adminApiUrl != null && adminApiUrl.isNotEmpty)
        'AGENTOS_ADMIN_API_URL': adminApiUrl,
      'HARNESS_DB_PATH': path.join(dataDir, 'harness.sqlite'),
      'DATA_DIR': dataDir,
      if (nodeBin != null && nodeBin.trim().isNotEmpty) 'NODE_BIN': nodeBin,
    };
    _addOptionalEngineEnvironment(environment, bundle.rootPath);

    final process = await Process.start(
      bundle.binaryPath,
      const [],
      mode: ProcessStartMode.normal,
      environment: environment,
      workingDirectory: bundle.rootPath,
    );
    _serverProcess = process;
    // Persist ownership so a host crash cannot leave a listener carrying the
    // previous instance's internal bearer token behind on the next startup.
    await ProcessRegistry.instance.registerProcess(
      pid: process.pid,
      port: _currentPort,
      processType: ProcessType.harnessServer,
    );

    final stdoutDone = _listenToProcessOutput(
      process.stdout,
      isError: false,
      logFile: logFile,
    );
    final stderrDone = _listenToProcessOutput(
      process.stderr,
      isError: true,
      logFile: logFile,
    );
    _processExitCleanup = process.exitCode.then((code) async {
      await ProcessRegistry.instance.unregisterProcess(process.pid);
      try {
        if (_serverProcess == process) {
          _serverProcess = null;
          _isRunning = false;
          _emitStatus(
            HarnessServerStatus(
              state: HarnessServerState.stopped,
              message: 'Harness server exited with code $code',
              port: _currentPort,
            ),
          );
        }
      } finally {
        // Let the last buffered output reach the log before the file is
        // closed; a stuck pipe must not delay shutdown for more than a moment.
        await Future.wait<void>([
          stdoutDone,
          stderrDone,
        ]).timeout(const Duration(seconds: 2), onTimeout: () => const <void>[]);
        logFile?.writeLine(
          'Harness server exited with code $code (pid=${process.pid})',
          stream: 'host',
        );
        await logFile?.close();
      }
    });

    _logger.info('启动 Harness server (pid=${process.pid}, port=$_currentPort)');
    logFile?.writeLine(
      'Starting Harness server (pid=${process.pid}, port=$_currentPort, '
      'bundle=${bundle.rootPath})',
      stream: 'host',
    );
    final ready = await _waitForServerReady(process);
    if (!ready) {
      const error = 'Harness server did not become ready';
      _logger.warning(error);
      logFile?.writeLine(error, stream: 'host');
      _emitStatus(
        HarnessServerStatus(
          state: HarnessServerState.error,
          message: error,
          port: _currentPort,
        ),
      );
      await stopServer();
      return const HarnessServerStartResult(success: false, error: error);
    }

    _isRunning = true;
    logFile?.writeLine(
      'Harness server is ready (pid=${process.pid}, port=$_currentPort)',
      stream: 'host',
    );
    _emitStatus(
      HarnessServerStatus(
        state: HarnessServerState.running,
        message: 'Harness server is running',
        port: _currentPort,
        pid: process.pid,
      ),
    );
    return HarnessServerStartResult(
      success: true,
      port: _currentPort,
      pid: process.pid,
    );
  }

  Future<void> stopServer() async {
    final process = _serverProcess;
    final exitCleanup = _processExitCleanup;
    _serverProcess = null;
    _isRunning = false;
    if (process != null) {
      try {
        process.kill(ProcessSignal.sigterm);
        await process.exitCode.timeout(const Duration(seconds: 5));
      } catch (_) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
      } finally {
        if (exitCleanup != null) {
          await exitCleanup;
        } else {
          await ProcessRegistry.instance.unregisterProcess(process.pid);
        }
      }
    }
    if (!_disposed) {
      _emitStatus(
        HarnessServerStatus(
          state: HarnessServerState.stopped,
          message: 'Harness server stopped',
          port: _currentPort,
        ),
      );
    }
  }

  Future<bool> healthCheck() async {
    if (!_isRunning) return false;
    try {
      final response = await http
          .get(
            Uri.parse('$apiBaseUrl/v1/threads'),
            headers: {'authorization': 'Bearer $_internalBearerToken'},
          )
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stopServer();
    await _statusController.close();
  }

  void _emitStatus(HarnessServerStatus status) {
    if (!_statusController.isClosed) _statusController.add(status);
  }

  Future<void> _ensureExecutable(String binaryPath) async {
    final stat = await FileStat.stat(binaryPath);
    if ((stat.mode & 0x49) == 0) {
      await Process.run('chmod', ['+x', binaryPath]);
    }
  }

  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _waitForServerReady(Process process) async {
    // Initial startup can include a one-time migration of large histories.
    // Process exit is still detected immediately by _serverProcess below.
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    while (DateTime.now().isBefore(deadline)) {
      if (_serverProcess != process) return false;
      try {
        final response = await http
            .get(
              Uri.parse('$apiBaseUrl/healthz'),
              headers: {'authorization': 'Bearer $_internalBearerToken'},
            )
            .timeout(const Duration(seconds: 2));
        if (response.statusCode == 200) return true;
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  Future<_HarnessBundle?> _findBundle() async {
    final platformInfo = _detectPlatform();
    if (platformInfo == null) return null;
    final binaryName = Platform.isWindows ? 'server.exe' : 'server';
    final candidates = <String>[];

    void addRoot(String root) {
      candidates.add(
        path.join(
          root,
          'harness_server',
          platformInfo,
          'bundle',
          'bin',
          binaryName,
        ),
      );
      candidates.add(
        path.join(
          root,
          'bin',
          'harness_server',
          platformInfo,
          'bundle',
          'bin',
          binaryName,
        ),
      );
    }

    if (RuntimeEnv.isBound) {
      for (final root in RuntimeEnv.binSearchPaths) {
        addRoot(root);
      }
    }

    final executableDir = path.dirname(Platform.resolvedExecutable);
    addRoot(executableDir);
    addRoot(path.join(executableDir, 'data'));
    addRoot(path.join(executableDir, '..', 'Resources'));

    final projectRoot = _findProjectRoot(Directory.current.path);
    if (projectRoot != null) addRoot(path.join(projectRoot, 'assets', 'bin'));

    final homeDir =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    if (homeDir.isNotEmpty) addRoot(path.join(homeDir, '.agentos', 'bin'));

    for (final candidate in candidates) {
      final normalized = path.normalize(candidate);
      if (!await File(normalized).exists()) continue;
      final bundleRoot = path.dirname(path.dirname(normalized));
      if (!await Directory(path.join(bundleRoot, 'lib')).exists()) {
        _logger.warning('忽略不完整的 Harness bundle（缺少 lib）: $bundleRoot');
        continue;
      }
      return _HarnessBundle(binaryPath: normalized, rootPath: bundleRoot);
    }
    return null;
  }

  String? _detectPlatform() {
    final os = Platform.isMacOS
        ? 'darwin'
        : Platform.isLinux
        ? 'linux'
        : Platform.isWindows
        ? 'windows'
        : null;
    if (os == null) return null;
    final version = Platform.version.toLowerCase();
    final arch = version.contains('arm64') || version.contains('aarch64')
        ? 'arm64'
        : version.contains('x64') || version.contains('x86_64')
        ? 'x64'
        : 'x64';
    return '$os-$arch';
  }

  String? _findProjectRoot(String startPath) {
    var current = Directory(startPath);
    for (var i = 0; i < 10; i++) {
      if (File(path.join(current.path, 'pubspec.yaml')).existsSync()) {
        return current.path;
      }
      final parent = current.parent;
      if (parent.path == current.path) break;
      current = parent;
    }
    return null;
  }

  void _addOptionalEngineEnvironment(
    Map<String, String> environment,
    String bundleRoot,
  ) {
    String? firstExisting(List<String> candidates) {
      for (final candidate in candidates) {
        if (File(candidate).existsSync()) return candidate;
      }
      return null;
    }

    final codexAppServer = firstExisting([
      path.join(
        bundleRoot,
        'vendor',
        'codex',
        'codex-rs',
        'target',
        'release',
        Platform.isWindows ? 'codex-app-server.exe' : 'codex-app-server',
      ),
      path.join(
        bundleRoot,
        'vendor',
        'codex',
        'codex-rs',
        'target',
        'debug',
        Platform.isWindows ? 'codex-app-server.exe' : 'codex-app-server',
      ),
    ]);
    if (codexAppServer != null) {
      environment['CODEX_APP_SERVER_BIN'] = codexAppServer;
    }

    final codexRelay = firstExisting([
      path.join(
        bundleRoot,
        'vendor',
        'codex-relay',
        'target',
        'release',
        Platform.isWindows ? 'codex-relay.exe' : 'codex-relay',
      ),
      path.join(
        bundleRoot,
        'vendor',
        'codex-relay',
        'target',
        'debug',
        Platform.isWindows ? 'codex-relay.exe' : 'codex-relay',
      ),
    ]);
    if (codexRelay != null) environment['CODEX_RELAY_BIN'] = codexRelay;

    // The sidecar process runs with bundleRoot as its working directory, so
    // DeepSeekAcpOptions discovers vendor/deepseek-harness there. Do not set
    // DEEPSEEK_HARNESS_HOME: that variable also selects the persistent DSH
    // state directory, and the installed bundle must remain read-only.
  }

  String _resolveDataRoot() => RuntimeEnv.isBound
      ? RuntimeEnv.dataDir
      : path.join(Directory.current.path, '.agentos', 'data');

  /// Same folder convention as the liteagent / opentool services:
  /// `<service log root>/harness_server`.
  String _resolveLogDir() {
    final fallback = path.join(_resolveDataRoot(), 'logs', logName);
    return RuntimeEnv.isBound
        ? (RuntimeEnv.serviceLogDir(logName) ?? fallback)
        : fallback;
  }

  /// Opens `<log dir>/harness_server_YYYY-MM-DD.log`. A log that cannot be
  /// opened is reported and skipped; it never blocks the sidecar.
  Future<ServiceLogFile?> _openServiceLog() async {
    final logDir = _resolveLogDir();
    final logFile = ServiceLogFile(directory: logDir, name: logName);
    try {
      await logFile.open();
      return logFile;
    } catch (error) {
      _logger.warning('Harness 日志文件无法创建 ($logDir): $error');
      return null;
    }
  }

  /// Routes one output stream of the sidecar line by line.
  ///
  /// Returns a future that completes when the stream is done, so the exit
  /// handler can wait for the last buffered lines.
  Future<void> _listenToProcessOutput(
    Stream<List<int>> stream, {
    required bool isError,
    required ServiceLogFile? logFile,
  }) {
    return stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) => _routeProcessLine(line, isError: isError, logFile: logFile),
        )
        .asFuture<void>()
        .catchError((Object _) {});
  }

  void _routeProcessLine(
    String line, {
    required bool isError,
    required ServiceLogFile? logFile,
  }) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    // Indentation is kept in the file so stack traces stay readable.
    logFile?.writeLine(line.trimRight(), stream: isError ? 'stderr' : 'stdout');
    if (isError) {
      _logger.warning(trimmed);
    } else {
      _logger.fine(trimmed);
    }
  }

  static String _createInternalBearerToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64UrlEncode(bytes);
  }
}
