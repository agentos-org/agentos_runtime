import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../host/runtime_host.dart';
import '../../i18n/runtime_i18n.dart';
import '../../logging/app_logger.dart';
import '../../model/model_repository.dart' show ModelTask;
import '../../system/system_info_service.dart';
import '../process_registry.dart';
import 'server_failure_extractor.dart';

/// TTS 服务实例
/// 管理 qwen3-tts-server 进程，用于文本转语音 (TTS)
class TtsServiceInstance {
  static final Logger _logger = AppLogger.ttsService;

  Process? _serverProcess;
  int _currentPort = 0;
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
      return TtsStartResult(
        success: true,
        port: _currentPort,
        pid: _serverProcess?.pid,
      );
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
      final availablePort = await _findAvailablePort();
      if (availablePort == null) {
        return TtsStartResult(
          success: false,
          error: 'noAvailablePort'.tr,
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

  /// 查找可用端口：优先使用首选端口，被占用时由 OS 随机分配
  Future<int?> _findAvailablePort() async {
    final preferred = ModelTask.tts.preferredPort;
    if (await _tryBindPort(preferred)) {
      _logger.fine('为 TTS 服务分配首选端口: $preferred');
      return preferred;
    }

    _logger.fine('首选端口 $preferred 不可用，由 OS 自动分配');
    try {
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      final port = socket.port;
      await socket.close();
      _logger.fine('为 TTS 服务分配 OS 端口: $port');
      return port;
    } catch (e) {
      _logger.warning('无法分配可用端口: $e');
      return null;
    }
  }

  Future<bool> _tryBindPort(int port) async {
    try {
      final socket = await ServerSocket.bind('127.0.0.1', port);
      await socket.close();
      return true;
    } catch (e) {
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
/// 支持按模型 ID 管理多个服务实例，允许不同 TTS 模型同时运行
class TtsService {
  static TtsService? _instance;
  static TtsService get instance => _instance ??= TtsService._();

  TtsService._();

  /// 按模型 ID 管理的服务实例
  final Map<String, TtsServiceInstance> _instances = {};

  final _statusController = StreamController<TtsServerStatus>.broadcast();

  Stream<TtsServerStatus> get statusStream => _statusController.stream;

  /// 是否有任何 TTS 实例在运行
  bool get isRunning => _instances.values.any((i) => i.isRunning);

  /// 兼容旧接口: 返回第一个运行中实例的 modelId
  String? get runningModelId =>
      _instances.values.where((i) => i.isRunning).firstOrNull?.currentModelId;

  /// 兼容旧接口: 返回第一个运行中实例的端口
  int? get currentPort =>
      _instances.values.where((i) => i.isRunning).firstOrNull?.currentPort;

  /// 兼容旧接口: 返回第一个运行中实例的 PID
  int? get pid =>
      _instances.values.where((i) => i.isRunning).firstOrNull?.pid;

  /// 兼容旧接口: 返回第一个运行中实例的 API 基础地址
  String? get apiBaseUrl =>
      _instances.values.where((i) => i.isRunning).firstOrNull?.apiBaseUrl;

  /// 获取所有正在运行的服务实例
  List<TtsServiceInstance> get runningInstances =>
      _instances.values.where((i) => i.isRunning).toList();

  /// 获取指定模型 ID 的服务实例
  TtsServiceInstance? getInstance(String modelId) => _instances[modelId];

  /// 检查指定模型是否在运行
  bool isModelRunning(String modelId) =>
      _instances[modelId]?.isRunning ?? false;

  Future<TtsStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? vocoderPath,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    final existing = _instances[modelId];
    if (existing != null && existing.isRunning) {
      return TtsStartResult(
        success: true,
        port: existing.currentPort,
        pid: existing.pid,
      );
    }

    final instance = TtsServiceInstance();
    _instances[modelId] = instance;

    instance.statusStream.listen((status) {
      _statusController.add(status);
    });

    return instance.startServer(
      modelPath: modelPath,
      modelId: modelId,
      vocoderPath: vocoderPath,
      binPath: binPath,
      port: port,
      threads: threads,
    );
  }

  /// 停止指定模型的 TTS 服务
  Future<void> stopServerByModelId(String modelId) async {
    final instance = _instances[modelId];
    if (instance != null) {
      await instance.stopServer();
      _instances.remove(modelId);
    }
  }

  /// 停止所有 TTS 服务（兼容旧接口）
  Future<void> stopServer() async {
    final allModelIds = _instances.keys.toList();
    for (final modelId in allModelIds) {
      await stopServerByModelId(modelId);
    }
  }

  Future<bool> healthCheck() async {
    final running = runningInstances;
    if (running.isEmpty) return false;
    return running.first.healthCheck();
  }

  /// 按模型 ID 健康检查
  Future<bool> healthCheckByModelId(String modelId) async {
    final instance = _instances[modelId];
    return instance?.healthCheck() ?? Future.value(false);
  }

  void dispose() {
    stopServer();
    _statusController.close();
    for (final instance in _instances.values) {
      instance.dispose();
    }
    _instances.clear();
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
