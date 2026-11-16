import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import '../../host/runtime_host.dart';
import '../../i18n/runtime_i18n.dart';
import '../../logging/app_logger.dart';

/// LiteAgent service status
enum AgentServerState { stopped, starting, running, error }

/// LiteAgent status information
class AgentServerStatus {
  final AgentServerState state;
  final String message;
  final int? port;
  final int? pid;

  const AgentServerStatus({
    required this.state,
    required this.message,
    this.port,
    this.pid,
  });
}

/// LiteAgent start result
class AgentServerStartResult {
  final bool success;
  final String? error;
  final int? port;
  final int? pid;

  const AgentServerStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });
}

/// LiteAgent service manager
///
/// Responsible for starting, stopping and managing the local LiteAgent process
/// The port is fixed at 9527 (configured through config.json)
class AgentServerService {
  static AgentServerService? _instance;
  static AgentServerService get instance =>
      _instance ??= AgentServerService._();

  AgentServerService._();

  static final Logger _logger = AppLogger.agentServer;

  Process? _serverProcess;
  bool _isRunning = false;
  String? _libraryPath;

  // Fixed port (kept consistent with config.json)
  static const int defaultPort = 9527;
  final int _currentPort = defaultPort;

  final _statusController = StreamController<AgentServerStatus>.broadcast();

  /// Service status stream
  Stream<AgentServerStatus> get statusStream => _statusController.stream;

  /// Whether it is currently running
  bool get isRunning => _isRunning;

  /// Current port
  int get currentPort => _currentPort;

  /// PID of the current child process (null when not running), used for monitoring/resource sampling
  int? get pid => _serverProcess?.pid;

  /// API base address
  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// Start LiteAgent
  Future<AgentServerStartResult> startServer() async {
    // If it is already running, stop it first
    if (_isRunning) {
      await stopServer();
    }

    // Find the binary path
    final binaryPath = await _findBinaryPath();
    if (binaryPath == null) {
      return AgentServerStartResult(
        success: false,
        error: 'liteAgentNotFound'.tr,
      );
    }

    // Check whether the binary exists
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return AgentServerStartResult(
        success: false,
        error: 'liteAgentBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // Clean up port usage before starting (consistent with lite_player_core)
    await _killProcessUsingPort(_currentPort);

    // Wait for the port to be released
    await Future.delayed(const Duration(milliseconds: 300));

    // Check whether the port is available
    final portAvailable = await _checkPortAvailable();
    if (!portAvailable) {
      final processInfo = await _findProcessOnPort(_currentPort);
      String errorMsg = 'portAlreadyInUse'.trParams({'port': '$_currentPort'});
      if (processInfo != null) {
        final (pid, processName) = processInfo;
        errorMsg +=
            '\n${'portOccupiedBy'.trParams({'name': processName, 'pid': '$pid'})}';
      }
      return AgentServerStartResult(success: false, error: errorMsg);
    }

    _statusController.add(
      AgentServerStatus(
        state: AgentServerState.starting,
        message: 'startingLiteAgent'.tr,
      ),
    );

    try {
      // Verify execute permission (Unix systems)
      if (!Platform.isWindows) {
        final stat = FileStat.statSync(binaryPath);
        final mode = stat.mode;
        if ((mode & 0x49) == 0) {
          await Process.run('chmod', ['+x', binaryPath]);
        }

        // macOS: remove the quarantine attributes (quarantine + provenance) to prevent Gatekeeper from blocking the run
        if (Platform.isMacOS) {
          final xattrResult = await Process.run('xattr', ['-cr', binaryPath]);
          if (xattrResult.exitCode != 0) {
            _logger.warning('xattr -cr 失败 (binary): ${xattrResult.stderr}');
          }
          if (_libraryPath != null) {
            final quarantineRoot =
                path.basename(_libraryPath!) == 'bin' &&
                    Directory(
                      path.join(path.dirname(_libraryPath!), 'lib'),
                    ).existsSync()
                ? path.dirname(_libraryPath!)
                : _libraryPath!;
            final xattrResult2 = await Process.run('xattr', [
              '-cr',
              quarantineRoot,
            ]);
            if (xattrResult2.exitCode != 0) {
              _logger.warning(
                'xattr -cr 失败 (bundle/libraryPath): ${xattrResult2.stderr}',
              );
            }
          }
        }
      }

      final homeDir =
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          Directory.current.path;
      final logDir =
          RuntimeEnv.serviceLogDir('agent_server') ??
          path.join(homeDir, '.agentos', 'log', 'agent_server');

      final dataDir = path.join(homeDir, '.agentos', 'data', 'agent_server');
      final dbDir = Directory(dataDir);
      if (!dbDir.existsSync()) {
        dbDir.createSync(recursive: true);
      }
      final dbPath = path.join(dataDir, 'agent.db');

      final environment = <String, String>{
        'AGENT_SERVER_PORT': _currentPort.toString(),
        'AGENT_SERVER_HOST': '0.0.0.0',
        'LOG_DIR': logDir,
        'DB_PATH': dbPath,
      };

      // Set the working directory to the agent_server directory (where config.json is located)
      // agent_server loads its configuration from the relative path bin/config.json
      final workingDir = _libraryPath != null
          ? path.dirname(_libraryPath!)
          : null;

      _logger.info('启动 agent_server: $binaryPath');
      _logger.info('工作目录: $workingDir');
      _logger.info('数据库路径: $dbPath');
      _logger.info('环境变量: $environment');

      // Start the process
      _serverProcess = await Process.start(
        binaryPath,
        [],
        mode: ProcessStartMode.normal,
        environment: environment,
        workingDirectory: workingDir,
      );

      _logger.info('agent_server 进程已启动, PID: ${_serverProcess!.pid}');

      // Listen to the process output and dispatch it to different Loggers by source
      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: false);
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: true);
      });

      // Listen for the process exit
      _serverProcess!.exitCode.then((code) {
        _logger.warning('agent_server 进程退出, exit code: $code');
        _isRunning = false;
        _statusController.add(
          AgentServerStatus(
            state: AgentServerState.stopped,
            message: 'liteAgentStoppedWithCode'.trParams({'code': '$code'}),
          ),
        );
      });

      // Wait for the service to be ready
      _logger.info('等待 agent_server 就绪 (端口 $_currentPort)...');
      final ready = await _waitForServerReady(
        timeout: const Duration(seconds: 30),
      );

      if (ready) {
        _logger.info('agent_server 就绪');
        _isRunning = true;
        _statusController.add(
          AgentServerStatus(
            state: AgentServerState.running,
            message: 'liteAgentRunning'.tr,
            port: _currentPort,
            pid: _serverProcess!.pid,
          ),
        );

        return AgentServerStartResult(
          success: true,
          port: _currentPort,
          pid: _serverProcess!.pid,
        );
      } else {
        _logger.severe('agent_server 启动超时 (30s)');
        _statusController.add(
          AgentServerStatus(
            state: AgentServerState.error,
            message: 'serviceStartTimeout'.tr,
            port: _currentPort,
          ),
        );
        await stopServer();
        return AgentServerStartResult(
          success: false,
          error: 'serviceStartTimeout'.tr,
        );
      }
    } catch (e) {
      _logger.severe('agent_server 启动异常: $e');
      _statusController.add(
        AgentServerStatus(
          state: AgentServerState.error,
          message: 'serviceStartFailed'.trParams({'error': '$e'}),
        ),
      );
      return AgentServerStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Stop the service
  Future<void> stopServer() async {
    if (_serverProcess != null) {
      _serverProcess!.kill(ProcessSignal.sigterm);

      try {
        await _serverProcess!.exitCode.timeout(const Duration(seconds: 5));
      } catch (e) {
        _serverProcess!.kill(ProcessSignal.sigkill);
      }

      _serverProcess = null;
    }

    _isRunning = false;
  }

  /// Health check
  Future<bool> healthCheck() async {
    if (!_isRunning) return false;

    try {
      // The health check endpoint of Agent Server is /api/v1/version
      final response = await http
          .get(Uri.parse('$apiBaseUrl/api/v1/version'))
          .timeout(const Duration(seconds: 5));

      return response.statusCode == 200;
    } catch (e) {
      // Try the root path
      try {
        final response = await http
            .get(Uri.parse(apiBaseUrl))
            .timeout(const Duration(seconds: 5));
        return response.statusCode == 200 || response.statusCode == 404;
      } catch (_) {
        return false;
      }
    }
  }

  /// Terminate the process occupying the given port (proactive cleanup before starting)
  Future<void> _killProcessUsingPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        // Use lsof to find the process occupying the port
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final output = result.stdout.toString().trim();
          if (output.isEmpty) {
            return;
          }

          final pids = output.split('\n').where((s) => s.isNotEmpty).toSet();
          final selfPid = io.pid;
          for (final pidStr in pids) {
            final targetPid = int.tryParse(pidStr);
            if (targetPid != null) {
              if (targetPid == selfPid) {
                _logger.fine('跳过当前进程 PID: $targetPid');
                continue;
              }
              _logger.info('检测到端口 $port 被占用，正在终止进程 PID: $targetPid');
              try {
                Process.killPid(targetPid, ProcessSignal.sigterm);
                await Future.delayed(const Duration(milliseconds: 100));
                try {
                  Process.killPid(targetPid, ProcessSignal.sigkill);
                } catch (_) {}
                _logger.info('已终止进程 PID: $targetPid');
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
          final selfPid = io.pid.toString();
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
            _logger.info('已终止进程 PID: $pidStr');
          }
        }
      }
    } catch (e) {
      _logger.warning('清理端口时发生错误: $e');
    }
  }

  /// Check whether the port is available
  Future<bool> _checkPortAvailable() async {
    // Check whether the port is available (use 0.0.0.0, consistent with the agent_server bind address)
    if (await _isPortAvailable(_currentPort)) {
      return true;
    }

    // The port is still occupied, try to release it again
    _logger.info('端口 $_currentPort 仍被占用，再次尝试释放...');

    await _killProcessUsingPort(_currentPort);
    await Future.delayed(const Duration(milliseconds: 500));

    return await _isPortAvailable(_currentPort);
  }

  /// Check whether the port is available
  Future<bool> _isPortAvailable(int port) async {
    try {
      // Bind with 0.0.0.0, consistent with agent_server
      final socket = await ServerSocket.bind('0.0.0.0', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }

  /// Find information about the process occupying the given port
  Future<(int, String)?> _findProcessOnPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final pidStr = result.stdout.toString().trim().split('\n').first;
          final pid = int.tryParse(pidStr);
          if (pid != null) {
            final psResult = await Process.run('ps', [
              '-p',
              pid.toString(),
              '-o',
              'comm=',
            ]);
            final processName = psResult.stdout.toString().trim();
            return (pid, processName);
          }
        }
      } else if (Platform.isWindows) {
        final result = await Process.run('netstat', ['-ano']);
        if (result.exitCode == 0) {
          final lines = result.stdout.toString().split('\n');
          for (final line in lines) {
            if (line.contains(':$port') && line.contains('LISTENING')) {
              final parts = line.trim().split(RegExp(r'\s+'));
              if (parts.isNotEmpty) {
                final pid = int.tryParse(parts.last);
                if (pid != null) {
                  final taskResult = await Process.run('tasklist', [
                    '/FI',
                    'PID eq $pid',
                    '/FO',
                    'CSV',
                    '/NH',
                  ]);
                  final taskOutput = taskResult.stdout.toString().trim();
                  if (taskOutput.isNotEmpty) {
                    final processName = taskOutput
                        .split(',')
                        .first
                        .replaceAll('"', '');
                    return (pid, processName);
                  }
                }
              }
            }
          }
        }
      }
    } catch (e) {
      _logger.warning('查找端口占用进程失败: $e');
    }
    return null;
  }

  /// Find the LiteAgent binary path
  Future<String?> _findBinaryPath() async {
    final platformInfo = _detectPlatform();
    if (platformInfo == null) {
      return null;
    }

    final binaryName = Platform.isWindows ? 'server.exe' : 'server';
    final binDir = 'agent_server';

    final possiblePaths = <String>[];

    // Lookup root directory injected by the host (embedded deployment, etc.; highest priority)
    if (RuntimeEnv.isBound) {
      for (final root in RuntimeEnv.binSearchPaths) {
        possiblePaths.add(
          path.join(
            root,
            'bin',
            binDir,
            platformInfo,
            'bundle',
            'bin',
            binaryName,
          ),
        );
        possiblePaths.add(
          path.join(root, binDir, platformInfo, 'bundle', 'bin', binaryName),
        );
        possiblePaths.add(
          path.join(root, 'bin', binDir, platformInfo, binaryName),
        );
        possiblePaths.add(path.join(root, binDir, platformInfo, binaryName));
      }
    }

    // Path after packaging
    final executableDir = path.dirname(Platform.resolvedExecutable);
    possiblePaths.add(
      path.join(
        executableDir,
        'bin',
        binDir,
        platformInfo,
        'bundle',
        'bin',
        binaryName,
      ),
    );
    possiblePaths.add(
      path.join(
        executableDir,
        'data',
        'bin',
        binDir,
        platformInfo,
        'bundle',
        'bin',
        binaryName,
      ),
    );
    possiblePaths.add(
      path.join(
        executableDir,
        '..',
        'Resources',
        'bin',
        binDir,
        platformInfo,
        'bundle',
        'bin',
        binaryName,
      ),
    );
    possiblePaths.add(
      path.join(executableDir, 'bin', binDir, platformInfo, binaryName),
    );
    possiblePaths.add(
      path.join(executableDir, 'data', 'bin', binDir, platformInfo, binaryName),
    );
    possiblePaths.add(
      path.join(
        executableDir,
        '..',
        'Resources',
        'bin',
        binDir,
        platformInfo,
        binaryName,
      ),
    );

    // Development environment path
    final devBinPath = _findDevBinaryPath(binDir, platformInfo, binaryName);
    if (devBinPath != null) {
      possiblePaths.add(devBinPath);
    }

    // User directory
    final homeDir =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    if (homeDir.isNotEmpty) {
      possiblePaths.add(
        path.join(
          homeDir,
          '.agentos',
          'bin',
          binDir,
          platformInfo,
          'bundle',
          'bin',
          binaryName,
        ),
      );
      possiblePaths.add(
        path.join(homeDir, '.agentos', 'bin', binDir, platformInfo, binaryName),
      );
    }

    final resolvedPath = await resolveBinaryFromCandidates(possiblePaths);
    if (resolvedPath == null) {
      return null;
    }

    if (resolvedPath.contains(
      '${path.separator}bundle${path.separator}bin${path.separator}',
    )) {
      final bundleDir = path.dirname(path.dirname(resolvedPath));
      if (!await Directory(path.join(bundleDir, 'lib')).exists()) {
        // liteagent_server has removed llamadart, and `dart build cli` no longer produces a lib directory,
        // so a missing lib is a normal bundle and must not be used as a reason to refuse starting agent_server.
        _logger.fine(
          'agent_server bundle 不含 lib 目录（无需 native library）: $bundleDir',
        );
      }
    }

    _libraryPath = path.dirname(resolvedPath);
    return resolvedPath;
  }

  /// Pick the first existing agent_server executable from the candidate paths by priority
  ///
  /// The `bundle/bin/server(.exe)` layout no longer requires a sibling `bundle/lib`:
  /// the current liteagent_server only depends on sqlite3 (falling back to winsqlite3.dll on Windows),
  /// the bundle produced by `dart build cli` has no lib directory, and the build script also treats this as normal.
  /// Forcing lib here would misjudge a newly packaged agent_server as incomplete and not start it,
  /// leaving nothing listening on 9527 and AgentKit initSession returning 502 (connection refused).
  static Future<String?> resolveBinaryFromCandidates(
    Iterable<String> candidates,
  ) async {
    for (final candidate in candidates) {
      final normalizedPath = path.normalize(candidate);
      if (await File(normalizedPath).exists()) {
        return normalizedPath;
      }
    }
    return null;
  }

  /// Detect the current platform
  String? _detectPlatform() {
    String os;
    String arch;

    if (Platform.isMacOS) {
      os = 'darwin';
    } else if (Platform.isLinux) {
      os = 'linux';
    } else if (Platform.isWindows) {
      os = 'windows';
    } else {
      _logger.severe('不支持的操作系统: ${Platform.operatingSystem}');
      return null;
    }

    final version = Platform.version;
    if (version.contains('arm64') || version.contains('aarch64')) {
      arch = 'arm64';
    } else if (version.contains('arm')) {
      arch = 'arm';
    } else if (version.contains('x64') || version.contains('x86_64')) {
      arch = 'x64';
    } else {
      _logger.warning('无法确定 CPU 架构，默认使用 x64');
      arch = 'x64';
    }

    return '$os-$arch';
  }

  /// Find the development environment binary path
  String? _findDevBinaryPath(
    String binDir,
    String platformInfo,
    String binaryName,
  ) {
    final executableDir = path.dirname(Platform.resolvedExecutable);

    final startDirs = [
      Directory.current.path,
      executableDir,
      path.normalize(
        path.join(executableDir, '..', '..', '..', '..', '..', '..', '..'),
      ),
    ];

    for (final startDir in startDirs) {
      final projectRoot = _findProjectRoot(startDir);
      if (projectRoot != null) {
        final bundleBinPath = path.join(
          projectRoot,
          'assets',
          'bin',
          binDir,
          platformInfo,
          'bundle',
          'bin',
          binaryName,
        );
        if (File(bundleBinPath).existsSync()) {
          return bundleBinPath;
        }
        final binPath = path.join(
          projectRoot,
          'assets',
          'bin',
          binDir,
          platformInfo,
          binaryName,
        );
        if (File(binPath).existsSync()) {
          return binPath;
        }
      }
    }

    final fallbackPaths = [
      path.join(
        Directory.current.path,
        'assets',
        'bin',
        binDir,
        platformInfo,
        'bundle',
        'bin',
        binaryName,
      ),
      path.join(
        Directory.current.path,
        'assets',
        'bin',
        binDir,
        platformInfo,
        binaryName,
      ),
      path.join(
        Directory.current.path,
        '..',
        'assets',
        'bin',
        binDir,
        platformInfo,
        binaryName,
      ),
      path.join(
        Directory.current.path,
        '..',
        '..',
        'assets',
        'bin',
        binDir,
        platformInfo,
        binaryName,
      ),
    ];

    for (final p in fallbackPaths) {
      if (File(p).existsSync()) {
        return path.normalize(p);
      }
    }

    return null;
  }

  /// Find the project root directory
  String? _findProjectRoot(String startDir) {
    var current = Directory(startDir);

    for (int i = 0; i < 10; i++) {
      final pubspec = File(path.join(current.path, 'pubspec.yaml'));
      if (pubspec.existsSync()) {
        return current.path;
      }

      final parent = current.parent;
      if (parent.path == current.path) {
        break;
      }
      current = parent;
    }

    return null;
  }

  /// Wait for the service to be ready
  Future<bool> _waitForServerReady({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final endTime = DateTime.now().add(timeout);
    var retryCount = 0;

    while (DateTime.now().isBefore(endTime)) {
      // Check whether the process is still alive
      if (_serverProcess == null) {
        _logger.severe('agent_server 进程对象为 null，可能已崩溃');
        return false;
      }

      try {
        final response = await http
            .get(Uri.parse('$apiBaseUrl/api/v1/version'))
            .timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          _logger.info('agent_server 健康检查通过 (第 ${retryCount + 1} 次)');
          return true;
        }
        _logger.fine(
          'agent_server 健康检查返回 ${response.statusCode} (第 ${retryCount + 1} 次)',
        );
      } catch (e) {
        if (retryCount % 5 == 0) {
          _logger.fine(
            'agent_server 未就绪: ${e.runtimeType} (第 ${retryCount + 1} 次)',
          );
        }
      }

      retryCount++;
      await Future.delayed(const Duration(milliseconds: 500));
    }

    _logger.warning('agent_server 健康检查超时，共尝试 $retryCount 次');
    return false;
  }

  void _routeProcessLog(String data, {required bool isError}) {
    // Route child process output line by line: normal output is logged as FINE and error output as WARNING,
    // so the activity monitor can filter by level (previously non-debug builds dropped normal output directly,
    // so categories such as liteagent / opentool / embedding did not receive the logs they should).
    for (final line in data.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (isError) {
        _logger.warning(trimmed);
      } else {
        _logger.fine(trimmed);
      }
    }
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}
