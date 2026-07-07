import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../host/runtime_host.dart';
import '../../i18n/runtime_i18n.dart';
import '../../logging/app_logger.dart';
import '../../system/system_info_service.dart';
import '../process_registry.dart';
import 'server_failure_extractor.dart';

/// TTS 服务实例
/// 管理 qwen3-tts-server 进程，用于文本转语音 (TTS)
class TtsServiceInstance {
  static final Logger _logger = AppLogger.ttsService;

  Process? _serverProcess;
  /// 固定端口：52400（与 ModelTask.tts 一致）
  int _currentPort = 52400;
  String? _currentModelPath;
  String? _currentModelId;
  bool _isRunning = false;
  final _statusController = StreamController<TtsServerStatus>.broadcast();
  String? _libraryPath;
  final List<String> _recentStderr = [];

  Stream<TtsServerStatus> get statusStream => _statusController.stream;

  bool get isRunning => _isRunning;

  int get currentPort => _currentPort;

  String? get currentModelPath => _currentModelPath;

  String? get currentModelId => _currentModelId;

  /// 当前子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get pid => _serverProcess?.pid;

  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  Future<TtsStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? vocoderPath,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    if (_isRunning) {
      await stopServer();
    }

    final modelFile = File(modelPath);
    if (!await modelFile.exists()) {
      return TtsStartResult(
        success: false,
        error: 'modelFileNotExist'.trParams({'path': modelPath}),
      );
    }

    final systemInfo = await SystemInfoService.instance.getSystemInfo();

    final binaryPath = binPath ?? await _findBinaryPath(systemInfo);
    if (binaryPath == null) {
      return TtsStartResult(
        success: false,
        error: 'ttsServerNotFound'.tr,
      );
    }

    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return TtsStartResult(
        success: false,
        error: 'ttsServerBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    if (port != null) {
      _currentPort = port;
    } else {
      final availablePort = await _checkPortAvailable();
      if (availablePort == null) {
        final processInfo = await _findProcessOnPort(52400);
        String errorMsg = 'portAlreadyInUse'.trParams({'port': '52400'});
        if (processInfo != null) {
          final (pid, processName) = processInfo;
          errorMsg += '\n${'portOccupiedBy'.trParams({'name': processName, 'pid': '$pid'})}';
        } else {
          errorMsg += '\n${'pleaseClosePortProgram'.tr}';
        }
        return TtsStartResult(
          success: false,
          error: errorMsg,
        );
      }
      _currentPort = availablePort;
    }

    final numThreads = threads > 0 ? threads : (systemInfo.cpuCores ~/ 2).clamp(1, 8);

    final args = [
      '--model', modelPath,
      '--port', _currentPort.toString(),
      '--host', '127.0.0.1',
      '--threads', numThreads.toString(),
    ];

    if (vocoderPath != null && vocoderPath.isNotEmpty) {
      args.addAll(['--vocoder', vocoderPath]);
    }

    _statusController.add(TtsServerStatus(
      state: TtsServerState.starting,
      message: 'startingTtsService'.tr,
    ));

    try {
      if (!Platform.isWindows) {
        final stat = FileStat.statSync(binaryPath);
        if ((stat.mode & 0x49) == 0) {
          await Process.run('chmod', ['+x', binaryPath]);
        }

        if (Platform.isMacOS) {
          await Process.run('xattr', ['-cr', binaryPath]);
          if (_libraryPath != null) {
            await Process.run('xattr', ['-cr', _libraryPath!]);
          }
        }
      }

      final environment = <String, String>{};
      if (Platform.isWindows) {
        final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
        environment['PATH'] = '${_libraryPath!};$systemRoot\\System32';
        environment['SystemRoot'] = systemRoot;
        environment['USERPROFILE'] = Platform.environment['USERPROFILE'] ?? '';
        environment['TEMP'] = Platform.environment['TEMP'] ?? '$systemRoot\\Temp';
        environment['TMP'] = Platform.environment['TMP'] ?? '$systemRoot\\Temp';
      } else {
        environment['PATH'] = _libraryPath!;
        environment['HOME'] = Platform.environment['HOME'] ?? '';
        environment['TMPDIR'] = Platform.environment['TMPDIR'] ?? '/tmp';
      }
      if (Platform.isMacOS) {
        environment['DYLD_LIBRARY_PATH'] = _libraryPath!;
        environment['GGML_METAL_PATH_RESOURCES'] = _libraryPath!;
      } else if (Platform.isLinux) {
        environment['LD_LIBRARY_PATH'] = _libraryPath!;
      }

      _logger.info('启动 qwen3-tts-server: $binaryPath ${args.join(' ')}');

      _serverProcess = await Process.start(
        binaryPath,
        args,
        mode: ProcessStartMode.normal,
        environment: environment,
        includeParentEnvironment: false,
        workingDirectory: _libraryPath,
      );

      _currentModelPath = modelPath;
      _currentModelId = modelId;

      // stdout 也纳入失败原因捕获缓冲：部分二进制把错误打印到 stdout，
      // 若只依赖 stderr，启动失败时可能既无 UI 原因也无日志可查
      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _captureStderr(data);
        _logger.fine(data);
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _captureStderr(data);
        _logger.warning(data);
      });

      _serverProcess!.exitCode.then((code) {
        final exitedModelId = _currentModelId;
        _isRunning = false;
        _currentModelId = null;
        _statusController.add(TtsServerStatus(
          state: TtsServerState.stopped,
          message: 'ttsServiceStoppedWithCode'.trParams({'code': '$code'}),
          modelId: exitedModelId,
        ));
      });

      // 等待服务就绪或进程提前退出
      final outcome = await _waitForServerReadyOrExit(
        timeout: const Duration(seconds: 120),
      );

      if (outcome.kind == _TStartupKind.ready) {
        _isRunning = true;
        _recentStderr.clear();

        await ProcessRegistry.instance.registerProcess(
          pid: _serverProcess!.pid,
          port: _currentPort,
          processType: ProcessType.ttsServer,
          modelId: modelId,
        );

        _statusController.add(TtsServerStatus(
          state: TtsServerState.running,
          message: 'ttsServiceRunning'.tr,
          port: _currentPort,
        ));

        return TtsStartResult(
          success: true,
          port: _currentPort,
          pid: _serverProcess!.pid,
        );
      } else if (outcome.kind == _TStartupKind.exited) {
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          'TTS 服务启动失败：进程提前退出 (exit code: ${outcome.exitCode})，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return TtsStartResult(
            success: false,
            error: 'serviceStartExitedWithCodeAndReason'.trParams({
              'code': '${outcome.exitCode}',
              'reason': reason,
            }),
          );
        }
        return TtsStartResult(
          success: false,
          error: 'serviceStartExitedWithCode'.trParams({'code': '${outcome.exitCode}'}),
        );
      } else {
        // timeout
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          'TTS 服务启动超时，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return TtsStartResult(
            success: false,
            error: 'serviceStartTimeoutWithDetails'.trParams({'reason': reason}),
          );
        }
        return TtsStartResult(
          success: false,
          error: 'serviceStartTimeout'.tr,
        );
      }
    } catch (e) {
      _logger.severe('TTS 服务启动异常: $e');
      _statusController.add(TtsServerStatus(
        state: TtsServerState.error,
        message: 'serviceStartFailed'.trParams({'error': '$e'}),
      ));
      return TtsStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  Future<void> stopServer() async {
    final stoppedModelId = _currentModelId;
    int? pidToUnregister;

    if (_serverProcess != null) {
      pidToUnregister = _serverProcess!.pid;
      _serverProcess!.kill(ProcessSignal.sigterm);

      try {
        await _serverProcess!.exitCode.timeout(const Duration(seconds: 5));
      } catch (e) {
        _serverProcess!.kill(ProcessSignal.sigkill);
      }

      _serverProcess = null;
    }

    if (pidToUnregister != null) {
      await ProcessRegistry.instance.unregisterProcess(pidToUnregister);
    }

    _isRunning = false;
    _currentModelPath = null;
    _currentModelId = null;

    _statusController.add(TtsServerStatus(
      state: TtsServerState.stopped,
      message: 'ttsServiceStopped'.tr,
      modelId: stoppedModelId,
    ));
  }

  Future<bool> healthCheck() async {
    if (!_isRunning) return false;

    try {
      final response = await http.get(
        Uri.parse('$apiBaseUrl/health'),
      ).timeout(const Duration(seconds: 5));

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  Future<int?> _checkPortAvailable() async {
    const port = 52400;

    if (await _isPortAvailable(port)) {
      return port;
    }

    _logger.info('端口 $port 被占用，尝试释放...');

    final killed = await _tryKillProcessOnPort(port);
    if (killed) {
      await Future.delayed(const Duration(milliseconds: 500));

      if (await _isPortAvailable(port)) {
        _logger.info('端口 $port 已成功释放');
        return port;
      }
    }

    return null;
  }

  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind('127.0.0.1', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }

  Future<(int, String)?> _findProcessOnPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final pidStr = result.stdout.toString().trim().split('\n').first;
          final pid = int.tryParse(pidStr);
          if (pid != null) {
            final psResult = await Process.run('ps', ['-p', pid.toString(), '-o', 'comm=']);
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
                  final taskResult = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH']);
                  final taskOutput = taskResult.stdout.toString().trim();
                  if (taskOutput.isNotEmpty) {
                    final processName = taskOutput.split(',').first.replaceAll('"', '');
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

  Future<bool> _tryKillProcessOnPort(int port) async {
    final processInfo = await _findProcessOnPort(port);
    if (processInfo == null) {
      return false;
    }

    final (pid, processName) = processInfo;
    final lowerName = processName.toLowerCase();

    final isOurProcess = lowerName.contains('llama-server') ||
        lowerName.contains('llama_server') ||
        lowerName.contains('qwen3-tts-server') ||
        lowerName.contains('qwen3_tts_server') ||
        lowerName.contains('qwen3-tts');

    if (!isOurProcess) {
      _logger.warning('端口 $port 被其他程序占用: $processName (PID: $pid)');
      return false;
    }

    _logger.info('发现残留进程: $processName (PID: $pid)，正在终止...');

    try {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/F', '/PID', pid.toString()]);
      } else {
        Process.killPid(pid, ProcessSignal.sigterm);
        await Future.delayed(const Duration(milliseconds: 300));

        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (_) {}
      }
      return true;
    } catch (e) {
      _logger.severe('终止进程失败: $e');
      return false;
    }
  }

  Future<String?> _findBinaryPath(SystemInfo systemInfo) async {
    final binDir = SystemInfoService.instance.getTtsBinaryDirectory(systemInfo);
    final binaryName = SystemInfoService.instance.getTtsBinaryName(systemInfo);

    final possiblePaths = <String>[];

    final executableDir = path.dirname(Platform.resolvedExecutable);
    // 宿主注入的查找根目录（嵌入式部署等，优先级最高）
    if (RuntimeEnv.isBound) {
      for (final root in RuntimeEnv.binSearchPaths) {
        possiblePaths.add(path.join(root, 'bin', binDir, binaryName));
        possiblePaths.add(path.join(root, binDir, binaryName));
      }
    }

    possiblePaths.add(path.join(executableDir, 'bin', binDir, binaryName));
    possiblePaths.add(path.join(executableDir, 'data', 'bin', binDir, binaryName));
    possiblePaths.add(path.join(executableDir, '..', 'Resources', 'bin', binDir, binaryName));

    final devBinPath = _findDevBinaryPath(binDir, binaryName);
    if (devBinPath != null) {
      possiblePaths.add(devBinPath);
    }

    final homeDir = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
    if (homeDir.isNotEmpty) {
      possiblePaths.add(path.join(homeDir, '.agentos', 'bin', binDir, binaryName));
    }

    possiblePaths.add(binaryName);

    for (final p in possiblePaths) {
      final normalizedPath = path.normalize(p);
      final file = File(normalizedPath);
      if (await file.exists()) {
        _libraryPath = path.dirname(normalizedPath);
        return normalizedPath;
      }
    }

    try {
      final result = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        [binaryName.replaceAll('.exe', '')],
      );
      if (result.exitCode == 0) {
        final foundPath = result.stdout.toString().trim().split('\n').first;
        _libraryPath = path.dirname(foundPath);
        return foundPath;
      }
    } catch (e) {
      // ignore
    }

    return null;
  }

  String? _findDevBinaryPath(String binDir, String binaryName) {
    final executableDir = path.dirname(Platform.resolvedExecutable);

    final startDirs = [
      Directory.current.path,
      executableDir,
      path.normalize(path.join(executableDir, '..', '..', '..', '..', '..', '..', '..')),
    ];

    for (final startDir in startDirs) {
      final projectRoot = _findProjectRoot(startDir);
      if (projectRoot != null) {
        final binPath = path.join(projectRoot, 'assets', 'bin', binDir, binaryName);
        if (File(binPath).existsSync()) {
          return binPath;
        }
      }
    }

    final fallbackPaths = [
      path.join(Directory.current.path, 'assets', 'bin', binDir, binaryName),
      path.join(Directory.current.path, '..', 'assets', 'bin', binDir, binaryName),
      path.join(Directory.current.path, '..', '..', 'assets', 'bin', binDir, binaryName),
    ];

    for (final p in fallbackPaths) {
      if (File(p).existsSync()) {
        return path.normalize(p);
      }
    }

    return null;
  }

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

  void _captureStderr(String chunk) {
    _recentStderr.add(chunk);
    if (_recentStderr.length > ServerFailureExtractor.maxStderrLines) {
      _recentStderr.removeAt(0);
    }
  }

  Future<_TStartupOutcome> _waitForServerReadyOrExit({
    required Duration timeout,
  }) async {
    final exitFuture = _serverProcess!.exitCode;
    final endTime = DateTime.now().add(timeout);

    while (DateTime.now().isBefore(endTime)) {
      final exitResult = await Future.any<Object?>([
        exitFuture.then((code) => code),
        Future.delayed(const Duration(milliseconds: 500), () => null),
      ]);

      if (exitResult is int) {
        return _TStartupOutcome.exited(exitResult);
      }

      try {
        final response = await http.get(
          Uri.parse('$apiBaseUrl/health'),
        ).timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          return _TStartupOutcome.ready;
        }
      } catch (e) {
        // 服务还未就绪
      }
    }

    return _TStartupOutcome.timeout;
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}

/// TTS 服务管理器（单例）
/// 管理 qwen3-tts-server 进程的启动、停止和生命周期
class TtsService {
  static TtsService? _instance;
  static TtsService get instance => _instance ??= TtsService._();

  TtsService._();

  TtsServiceInstance? _serviceInstance;

  final _statusController = StreamController<TtsServerStatus>.broadcast();

  Stream<TtsServerStatus> get statusStream => _statusController.stream;

  TtsServiceInstance? get serviceInstance => _serviceInstance;

  bool get isRunning => _serviceInstance?.isRunning ?? false;

  String? get runningModelId => _serviceInstance?.currentModelId;

  int? get currentPort => _serviceInstance?.currentPort;

  /// 当前子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get pid => _serviceInstance?.pid;

  String? get apiBaseUrl => _serviceInstance?.apiBaseUrl;

  Future<TtsStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? vocoderPath,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    _serviceInstance ??= TtsServiceInstance();

    _serviceInstance!.statusStream.listen((status) {
      _statusController.add(status);
    });

    return _serviceInstance!.startServer(
      modelPath: modelPath,
      modelId: modelId,
      vocoderPath: vocoderPath,
      binPath: binPath,
      port: port,
      threads: threads,
    );
  }

  Future<void> stopServer() async {
    if (_serviceInstance != null) {
      await _serviceInstance!.stopServer();
    }
  }

  Future<bool> healthCheck() async {
    return _serviceInstance?.healthCheck() ?? Future.value(false);
  }

  void dispose() {
    stopServer();
    _statusController.close();
    _serviceInstance?.dispose();
    _serviceInstance = null;
  }
}

class TtsStartResult {
  final bool success;
  final String? error;
  final int? port;
  final int? pid;

  const TtsStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });
}

enum TtsServerState {
  stopped,
  starting,
  running,
  error,
}

class TtsServerStatus {
  final TtsServerState state;
  final String message;
  final int? port;
  final String? modelId;

  const TtsServerStatus({
    required this.state,
    required this.message,
    this.port,
    this.modelId,
  });
}

enum _TStartupKind { ready, timeout, exited }

class _TStartupOutcome {
  final _TStartupKind kind;
  final int? exitCode;
  const _TStartupOutcome._(this.kind, {this.exitCode});
  static const ready = _TStartupOutcome._(_TStartupKind.ready);
  static const timeout = _TStartupOutcome._(_TStartupKind.timeout);
  factory _TStartupOutcome.exited(int code) =>
      _TStartupOutcome._(_TStartupKind.exited, exitCode: code);
}
