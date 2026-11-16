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

/// Opentool Daemon service status
enum OpentoolDaemonState { stopped, starting, running, error }

/// Opentool Daemon status information
class OpentoolDaemonStatus {
  final OpentoolDaemonState state;
  final String message;
  final int? port;
  final int? pid;

  const OpentoolDaemonStatus({
    required this.state,
    required this.message,
    this.port,
    this.pid,
  });
}

/// Opentool Daemon start result
class OpentoolDaemonStartResult {
  final bool success;
  final String? error;
  final int? port;
  final int? pid;

  const OpentoolDaemonStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });
}

/// Opentool Daemon service manager
///
/// Responsible for starting, stopping and managing the opentool-util-daemon process
/// The port is fixed at 19627 (configured through config.json)
class OpentoolDaemonService {
  static OpentoolDaemonService? _instance;
  static OpentoolDaemonService get instance =>
      _instance ??= OpentoolDaemonService._();

  OpentoolDaemonService._();

  static final Logger _logger = AppLogger.opentoolDaemon;

  /// Optional host-management credential file injected by embedded hosts.
  /// The token itself never appears in process arguments or logs.
  static String? hostTokenFilePath;

  Process? _daemonProcess;
  bool _isRunning = false;
  bool _disposed = false;
  Future<void>? _disposeFuture;
  String? _daemonPath;

  // Fixed port (kept consistent with config.json)
  static const int defaultPort = 19627;
  final int _currentPort = defaultPort;

  final _statusController = StreamController<OpentoolDaemonStatus>.broadcast();

  /// Service status stream
  Stream<OpentoolDaemonStatus> get statusStream => _statusController.stream;

  /// Whether it is currently running
  bool get isRunning => _isRunning;

  /// Current port
  int get currentPort => _currentPort;

  /// PID of the current child process (null when not running), used for monitoring/resource sampling
  int? get pid => _daemonProcess?.pid;

  /// API base address
  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// Start the Opentool Daemon
  Future<OpentoolDaemonStartResult> startDaemon() async {
    // If it is already running, stop it first
    if (_isRunning) {
      await stopDaemon();
    }

    // Find the binary path
    final binaryPath = await _findDaemonBinary();
    if (binaryPath == null) {
      return OpentoolDaemonStartResult(
        success: false,
        error: 'opentoolDaemonNotFound'.tr,
      );
    }

    // Check whether the binary exists
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return OpentoolDaemonStartResult(
        success: false,
        error: 'opentoolDaemonBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // Clean up port usage before starting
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
      return OpentoolDaemonStartResult(success: false, error: errorMsg);
    }

    _emitStatus(
      OpentoolDaemonStatus(
        state: OpentoolDaemonState.starting,
        message: 'startingOpentoolDaemon'.tr,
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
          await Process.run('xattr', ['-cr', binaryPath]);
          if (_daemonPath != null) {
            await Process.run('xattr', ['-cr', _daemonPath!]);
          }
        }
      }

      final workingDir = _daemonPath != null
          ? path.dirname(_daemonPath!) // darwin-arm64/ -> opentool-daemon/
          : null;

      final homeDir =
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          Directory.current.path;
      final logDir =
          RuntimeEnv.serviceLogDir('opentool_daemon') ??
          path.join(homeDir, '.agentos', 'log', 'opentool_daemon');

      final autoRestore = await readAutoRestoreSetting();
      final args = <String>[
        autoRestore ? '--auto-restore' : '--no-auto-restore',
      ];

      _logger.info('启动 daemon: $binaryPath $args');
      _logger.info('工作目录: $workingDir');
      _logger.info('日志目录: $logDir');

      // Start the process
      final environment = <String, String>{'LOG_DIR': logDir};
      final tokenFile = hostTokenFilePath;
      if (tokenFile != null && tokenFile.isNotEmpty) {
        environment['OPENTOOL_HOST_TOKEN_FILE'] = tokenFile;
      }
      _daemonProcess = await Process.start(
        binaryPath,
        args,
        mode: ProcessStartMode.normal,
        workingDirectory: workingDir,
        environment: environment,
      );

      // Listen to the process output and dispatch it to different Loggers by source
      _daemonProcess!.stdout.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: false);
      });

      _daemonProcess!.stderr.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: true);
      });

      // Listen for the process exit
      _daemonProcess!.exitCode.then((code) {
        _isRunning = false;
        _emitStatus(
          OpentoolDaemonStatus(
            state: OpentoolDaemonState.stopped,
            message: 'opentoolDaemonStoppedWithCode'.trParams({
              'code': '$code',
            }),
          ),
        );
      });

      // Wait for the service to be ready
      final ready = await _waitForDaemonReady(
        timeout: const Duration(seconds: 30),
      );

      if (ready) {
        _isRunning = true;
        _emitStatus(
          OpentoolDaemonStatus(
            state: OpentoolDaemonState.running,
            message: 'opentoolDaemonRunning'.tr,
            port: _currentPort,
            pid: _daemonProcess!.pid,
          ),
        );

        return OpentoolDaemonStartResult(
          success: true,
          port: _currentPort,
          pid: _daemonProcess!.pid,
        );
      } else {
        _emitStatus(
          OpentoolDaemonStatus(
            state: OpentoolDaemonState.error,
            message: 'serviceStartTimeout'.tr,
            port: _currentPort,
          ),
        );
        await stopDaemon();
        return OpentoolDaemonStartResult(
          success: false,
          error: 'serviceStartTimeout'.tr,
        );
      }
    } catch (e) {
      _emitStatus(
        OpentoolDaemonStatus(
          state: OpentoolDaemonState.error,
          message: 'serviceStartFailed'.trParams({'error': '$e'}),
        ),
      );
      return OpentoolDaemonStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Stop the service
  Future<void> stopDaemon() async {
    if (_disposed) return;

    // 1. if there is a process we started ourselves, stop it first
    if (_daemonProcess != null) {
      final process = _daemonProcess!;
      process.kill(ProcessSignal.sigterm);

      try {
        await process.exitCode.timeout(const Duration(seconds: 5));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
        } on TimeoutException {
          _logger.warning('Opentool daemon did not exit after SIGKILL');
        }
      }

      _daemonProcess = null;
    }

    // 2. clean up all processes occupying the port (including externally started instances)
    await _killProcessUsingPort(_currentPort);

    _isRunning = false;

    _emitStatus(
      OpentoolDaemonStatus(
        state: OpentoolDaemonState.stopped,
        message: 'opentoolDaemonStopped'.tr,
      ),
    );
  }

  /// Health check
  Future<bool> healthCheck() async {
    if (!_isRunning) return false;

    try {
      final response = await http
          .get(Uri.parse('$apiBaseUrl/opentool-daemon/version'))
          .timeout(const Duration(seconds: 5));

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  /// Check whether the port is available (with a second retry)
  Future<bool> _checkPortAvailable() async {
    if (await _isPortAvailable(_currentPort)) {
      return true;
    }

    _logger.info('端口 $_currentPort 仍被占用，再次尝试释放...');
    await _killProcessUsingPort(_currentPort);
    await Future.delayed(const Duration(milliseconds: 500));

    return await _isPortAvailable(_currentPort);
  }

  /// Check whether the port is available
  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind('127.0.0.1', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }

  /// Kill the process occupying the given port
  Future<void> _killProcessUsingPort(int port) async {
    try {
      _logger.fine('检查端口 $port 是否被占用...');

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
      _logger.severe('清理端口时发生错误: $e');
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

  /// Find the Opentool Daemon binary path
  Future<String?> _findDaemonBinary() async {
    final platformInfo = _detectPlatform();
    if (platformInfo == null) {
      return null;
    }

    final binaryName = Platform.isWindows ? 'opentoold.exe' : 'opentoold';
    final binDir = 'opentool-daemon';

    final possiblePaths = <String>[];

    // Lookup root directory injected by the host (embedded deployment, etc.; highest priority)
    if (RuntimeEnv.isBound) {
      for (final root in RuntimeEnv.binSearchPaths) {
        possiblePaths.add(
          path.join(root, 'bin', binDir, platformInfo, binaryName),
        );
        possiblePaths.add(path.join(root, binDir, platformInfo, binaryName));
      }
    }

    // Path after packaging
    final executableDir = path.dirname(Platform.resolvedExecutable);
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
        path.join(homeDir, '.agentos', 'bin', binDir, platformInfo, binaryName),
      );
    }

    for (final p in possiblePaths) {
      final normalizedPath = path.normalize(p);
      final file = File(normalizedPath);
      if (await file.exists()) {
        _daemonPath = path.dirname(normalizedPath);
        _logger.info('找到二进制文件: $normalizedPath');
        return normalizedPath;
      }
    }

    _logger.warning('未找到二进制文件，尝试路径: $possiblePaths');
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
      _logger.warning('不支持的操作系统: ${Platform.operatingSystem}');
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
  Future<bool> _waitForDaemonReady({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final endTime = DateTime.now().add(timeout);

    while (DateTime.now().isBefore(endTime)) {
      try {
        final response = await http
            .get(Uri.parse('$apiBaseUrl/opentool-daemon/version'))
            .timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          _logger.info('Daemon 已就绪');
          return true;
        }
      } catch (e) {
        // The service is not ready yet, keep waiting
      }

      await Future.delayed(const Duration(milliseconds: 500));
    }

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

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    if (_disposed) return;
    await stopDaemon();
    _disposed = true;
    await _statusController.close();
  }

  void _emitStatus(OpentoolDaemonStatus status) {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add(status);
  }

  static String get _settingsPath {
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return '$home/.agentos/opentool_settings.json';
  }

  static Future<bool> readAutoRestoreSetting() async {
    try {
      final file = File(_settingsPath);
      if (await file.exists()) {
        final content = await file.readAsString();
        if (content.isNotEmpty) {
          final data = jsonDecode(content) as Map<String, dynamic>;
          return data['autoRestore'] as bool? ?? true;
        }
      }
    } catch (_) {}
    return true;
  }

  static Future<void> saveAutoRestoreSetting(bool value) async {
    try {
      final file = File(_settingsPath);
      final dir = file.parent;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      Map<String, dynamic> data = {};
      if (await file.exists()) {
        try {
          final content = await file.readAsString();
          if (content.isNotEmpty) {
            data = jsonDecode(content) as Map<String, dynamic>;
          }
        } catch (_) {}
      }
      data['autoRestore'] = value;
      await file.writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  /// Find the absolute path of the built-in opentool-server directory
  /// This directory contains builtin_servers.json and the .ots files in the platform subdirectories
  static Future<String?> findBuiltinServerDir() async {
    const serverDir = 'opentool-server';

    final searchDirs = <String>[];

    final executableDir = path.dirname(Platform.resolvedExecutable);
    searchDirs.add(path.join(executableDir, 'bin', serverDir));
    searchDirs.add(path.join(executableDir, 'data', 'bin', serverDir));
    searchDirs.add(
      path.join(executableDir, '..', 'Resources', 'bin', serverDir),
    );

    final devPaths = _findDevServerDirs(serverDir);
    searchDirs.addAll(devPaths);

    for (final dir in searchDirs) {
      final normalized = path.normalize(dir);
      final manifestFile = File(path.join(normalized, 'manifest.json'));
      if (await manifestFile.exists()) {
        return normalized;
      }
    }

    return null;
  }

  static List<String> _findDevServerDirs(String serverDir) {
    final result = <String>[];
    final executableDir = path.dirname(Platform.resolvedExecutable);

    final startDirs = [
      Directory.current.path,
      executableDir,
      path.normalize(
        path.join(executableDir, '..', '..', '..', '..', '..', '..', '..'),
      ),
    ];

    for (final startDir in startDirs) {
      var current = Directory(startDir);
      for (int i = 0; i < 10; i++) {
        final pubspec = File(path.join(current.path, 'pubspec.yaml'));
        if (pubspec.existsSync()) {
          result.add(path.join(current.path, 'assets', 'bin', serverDir));
          break;
        }
        final parent = current.parent;
        if (parent.path == current.path) break;
        current = parent;
      }
    }

    result.add(path.join(Directory.current.path, 'assets', 'bin', serverDir));
    return result;
  }
}
