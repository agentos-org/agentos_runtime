import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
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

/// Whisper service instance
/// Manages the whisper.cpp server process, used for speech recognition (ASR)
class WhisperServiceInstance {
  static final Logger _logger = AppLogger.whisperService;
  
  Process? _serverProcess;
  int _currentPort = 0;
  String? _currentModelPath;
  String? _currentModelId;
  bool _isRunning = false;
  final _statusController = StreamController<WhisperServerStatus>.broadcast();
  String? _libraryPath;
  final List<String> _recentStderr = [];

  /// Service status stream
  Stream<WhisperServerStatus> get statusStream => _statusController.stream;

  /// Whether it is currently running
  bool get isRunning => _isRunning;

  /// Current port
  int get currentPort => _currentPort;

  /// Current model path
  String? get currentModelPath => _currentModelPath;
  
  /// Current model ID
  String? get currentModelId => _currentModelId;

  /// PID of the current child process (null when not running), used for monitoring/resource sampling
  int? get pid => _serverProcess?.pid;

  /// API base address
  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// Start the service
  Future<WhisperStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    // If it is already running, stop it first
    if (_isRunning) {
      await stopServer();
    }

    // Check whether the model file exists
    final modelFile = File(modelPath);
    if (!await modelFile.exists()) {
      return WhisperStartResult(
        success: false,
        error: 'modelFileNotExist'.trParams({'path': modelPath}),
      );
    }

    // Get the system information
    final systemInfo = await SystemInfoService.instance.getSystemInfo();

    // Determine the binary path
    final binaryPath = binPath ?? await _findBinaryPath(systemInfo);
    if (binaryPath == null) {
      return WhisperStartResult(
        success: false,
        error: 'whisperServerNotFound'.tr,
      );
    }

    // Check whether the binary exists
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return WhisperStartResult(
        success: false,
        error: 'whisperServerBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    if (port != null) {
      _currentPort = port;
    } else {
      final availablePort = await _findAvailablePort();
      if (availablePort == null) {
        return WhisperStartResult(
          success: false,
          error: 'noAvailablePort'.tr,
        );
      }
      _currentPort = availablePort;
    }

    // Determine the thread count
    final numThreads = threads > 0 ? threads : (systemInfo.cpuCores ~/ 2).clamp(1, 8);

    // Check whether the built-in ffmpeg exists
    final ffmpegName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final ffmpegPath = _libraryPath != null 
        ? path.join(_libraryPath!, ffmpegName) 
        : null;
    final hasBundledFfmpeg = ffmpegPath != null && File(ffmpegPath).existsSync();

    if (!hasBundledFfmpeg) {
      return WhisperStartResult(
        success: false,
        error: 'ffmpegNotFound'.tr,
      );
    }

    // Build the start arguments
    final args = [
      '--model', modelPath,
      '--port', _currentPort.toString(),
      '--host', '127.0.0.1',
      '--threads', numThreads.toString(),
      // Use the OpenAI-compatible API path
      '--inference-path', '/v1/audio/transcriptions',
      // Enable ffmpeg conversion to support more audio formats
      '--convert',
    ];

    _statusController.add(WhisperServerStatus(
      state: WhisperServerState.starting,
      message: 'startingWhisperService'.tr,
    ));

    try {
      // Verify execute permission (Unix systems)
      if (!Platform.isWindows) {
        for (final bin in [binaryPath, ffmpegPath!]) {
          final stat = FileStat.statSync(bin);
          if ((stat.mode & 0x49) == 0) {
            await Process.run('chmod', ['+x', bin]);
          }
        }
        
        // macOS: remove the quarantine attributes (quarantine + provenance) to prevent Gatekeeper from blocking the run
        if (Platform.isMacOS) {
          await Process.run('xattr', ['-cr', binaryPath]);
          if (_libraryPath != null) {
            await Process.run('xattr', ['-cr', _libraryPath!]);
          }
        }
      }

      // Build a fully isolated set of environment variables that does not inherit the parent process environment, to avoid using the host machine's ffmpeg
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

      _logger.info('启动 whisper-server: $binaryPath ${args.join(' ')}');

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

      // Listen to the process output
      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _logger.fine(data);
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _captureStderr(data);
        _logger.warning(data);
      });

      // Listen for the process exit
      _serverProcess!.exitCode.then((code) {
        final exitedModelId = _currentModelId;
        _isRunning = false;
        _currentModelId = null;
        _statusController.add(WhisperServerStatus(
          state: WhisperServerState.stopped,
          message: 'whisperServiceStoppedWithCode'.trParams({'code': '$code'}),
          modelId: exitedModelId,
        ));
      });

      // Wait for the service to be ready or the process to exit early
      final outcome = await _waitForServerReadyOrExit(
        timeout: const Duration(seconds: 60),
      );
      
      if (outcome.kind == _WStartupKind.ready) {
        _isRunning = true;
        _recentStderr.clear();
        
        // Register the process in the ProcessRegistry
        await ProcessRegistry.instance.registerProcess(
          pid: _serverProcess!.pid,
          port: _currentPort,
          processType: ProcessType.whisperServer,
          modelId: modelId,
        );
        
        _statusController.add(WhisperServerStatus(
          state: WhisperServerState.running,
          message: 'whisperServiceRunning'.tr,
          port: _currentPort,
        ));

        return WhisperStartResult(
          success: true,
          port: _currentPort,
          pid: _serverProcess!.pid,
        );
      } else if (outcome.kind == _WStartupKind.exited) {
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          'Whisper 服务启动失败：进程提前退出 (exit code: ${outcome.exitCode})，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return WhisperStartResult(
            success: false,
            error: 'serviceStartExitedWithCodeAndReason'.trParams({
              'code': '${outcome.exitCode}',
              'reason': reason,
            }),
          );
        }
        return WhisperStartResult(
          success: false,
          error: 'serviceStartExitedWithCode'.trParams({'code': '${outcome.exitCode}'}),
        );
      } else {
        // timeout
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          'Whisper 服务启动超时，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return WhisperStartResult(
            success: false,
            error: 'serviceStartTimeoutWithDetails'.trParams({'reason': reason}),
          );
        }
        return WhisperStartResult(
          success: false,
          error: 'serviceStartTimeout'.tr,
        );
      }
    } catch (e) {
      _logger.severe('Whisper 服务启动异常: $e');
      _statusController.add(WhisperServerStatus(
        state: WhisperServerState.error,
        message: 'serviceStartFailed'.trParams({'error': '$e'}),
      ));
      return WhisperStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Stop the service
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
    
    // Unregister the process from the ProcessRegistry
    if (pidToUnregister != null) {
      await ProcessRegistry.instance.unregisterProcess(pidToUnregister);
    }
    
    _isRunning = false;
    _currentModelPath = null;
    _currentModelId = null;
    
    _statusController.add(WhisperServerStatus(
      state: WhisperServerState.stopped,
      message: 'whisperServiceStopped'.tr,
      modelId: stoppedModelId,
    ));
  }

  /// Health check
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

  /// Speech to text (from a file)
  /// 
  /// [audioFilePath] audio file path (supports formats such as wav, mp3, m4a)
  /// [language] language code (such as 'zh', 'en'; leave empty to auto-detect)
  /// [translate] whether to translate into English
  Future<TranscriptionResult> transcribeFile({
    required String audioFilePath,
    String? language,
    bool translate = false,
  }) async {
    if (!_isRunning) {
      return TranscriptionResult(
        success: false,
        error: 'whisperServiceNotRunning'.tr,
      );
    }

    final audioFile = File(audioFilePath);
    if (!await audioFile.exists()) {
      return TranscriptionResult(
        success: false,
        error: 'audioFileNotExist'.trParams({'path': audioFilePath}),
      );
    }

    try {
      final audioBytes = await audioFile.readAsBytes();
      return transcribeBytes(
        audioData: audioBytes,
        fileName: path.basename(audioFilePath),
        language: language,
        translate: translate,
      );
    } catch (e) {
      return TranscriptionResult(
        success: false,
        error: 'readAudioFileFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Speech to text (from byte data)
  /// 
  /// [audioData] audio data
  /// [fileName] file name (used to determine the format)
  /// [language] language code
  /// [translate] whether to translate into English
  Future<TranscriptionResult> transcribeBytes({
    required Uint8List audioData,
    required String fileName,
    String? language,
    bool translate = false,
  }) async {
    if (!_isRunning) {
      return TranscriptionResult(
        success: false,
        error: 'whisperServiceNotRunning'.tr,
      );
    }

    try {
      // Build the multipart request (using the OpenAI-compatible endpoint)
      final uri = Uri.parse('$apiBaseUrl/v1/audio/transcriptions');
      final request = http.MultipartRequest('POST', uri);
      
      // Add the audio file
      request.files.add(http.MultipartFile.fromBytes(
        'file',
        audioData,
        filename: fileName,
      ));
      
      // Add the parameters
      if (language != null && language.isNotEmpty) {
        request.fields['language'] = language;
      }
      if (translate) {
        request.fields['translate'] = 'true';
      }
      request.fields['response_format'] = 'json';

      final streamedResponse = await request.send().timeout(
        const Duration(minutes: 5),
      );
      final response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode == 200) {
        final json = jsonDecode(response.body);
        return TranscriptionResult(
          success: true,
          text: json['text']?.toString().trim() ?? '',
          language: json['language']?.toString(),
          duration: (json['duration'] as num?)?.toDouble(),
        );
      } else {
        return TranscriptionResult(
          success: false,
          error: 'httpErrorWithBody'.trParams({'code': '${response.statusCode}', 'body': response.body}),
        );
      }
    } catch (e) {
      return TranscriptionResult(
        success: false,
        error: 'transcriptionFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Find an available port: use the preferred port first, and let the OS assign one at random when it is occupied
  Future<int?> _findAvailablePort() async {
    final preferred = ModelTask.asr.preferredPort;
    if (await _tryBindPort(preferred)) {
      _logger.fine('为 Whisper 服务分配首选端口: $preferred');
      return preferred;
    }

    _logger.fine('首选端口 $preferred 不可用，由 OS 自动分配');
    try {
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      final port = socket.port;
      await socket.close();
      _logger.fine('为 Whisper 服务分配 OS 端口: $port');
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

  /// Find the whisper-server binary path
  Future<String?> _findBinaryPath(SystemInfo systemInfo) async {
    final binDir = SystemInfoService.instance.getWhisperBinaryDirectory(systemInfo);
    final binaryName = SystemInfoService.instance.getWhisperBinaryName(systemInfo);
    
    final possiblePaths = <String>[];
    
    final executableDir = path.dirname(Platform.resolvedExecutable);
    // Lookup root directory injected by the host (embedded deployment, etc.; highest priority)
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
      // Ignore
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

  Future<_WStartupOutcome> _waitForServerReadyOrExit({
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
        return _WStartupOutcome.exited(exitResult);
      }

      try {
        final response = await http.get(
          Uri.parse('$apiBaseUrl/health'),
        ).timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          return _WStartupOutcome.ready;
        }
      } catch (e) {
        // The service is not ready yet
      }
    }

    return _WStartupOutcome.timeout;
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}

/// Whisper service manager
/// Responsible for starting, stopping and managing the whisper.cpp server process
class WhisperService {
  static WhisperService? _instance;
  static WhisperService get instance => _instance ??= WhisperService._();

  WhisperService._();

  /// Service instance
  WhisperServiceInstance? _serviceInstance;
  
  /// Global status stream controller
  final _statusController = StreamController<WhisperServerStatus>.broadcast();
  
  /// Global service status stream
  Stream<WhisperServerStatus> get statusStream => _statusController.stream;

  /// Get the service instance
  WhisperServiceInstance? get serviceInstance => _serviceInstance;
  
  /// Whether it is currently running
  bool get isRunning => _serviceInstance?.isRunning ?? false;
  
  /// Model ID currently running
  String? get runningModelId => _serviceInstance?.currentModelId;
  
  /// Current port
  int? get currentPort => _serviceInstance?.currentPort;

  /// PID of the current child process (null when not running), used for monitoring/resource sampling
  int? get pid => _serviceInstance?.pid;
  
  /// API base address
  String? get apiBaseUrl => _serviceInstance?.apiBaseUrl;

  /// Start the Whisper service
  /// 
  /// [modelPath] path of the Whisper GGML model file
  /// [modelId] model ID
  /// [binPath] whisper-server binary file path (optional, detected automatically)
  /// [port] service port (optional, assigned automatically)
  /// [threads] number of threads (0 means automatic)
  Future<WhisperStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    // Get or create the service instance
    _serviceInstance ??= WhisperServiceInstance();
    
    // Forward the instance status to the global status stream
    _serviceInstance!.statusStream.listen((status) {
      _statusController.add(status);
    });
    
    // Start the service
    return _serviceInstance!.startServer(
      modelPath: modelPath,
      modelId: modelId,
      binPath: binPath,
      port: port,
      threads: threads,
    );
  }
  
  /// Stop the service
  Future<void> stopServer() async {
    if (_serviceInstance != null) {
      await _serviceInstance!.stopServer();
    }
  }
  
  /// Health check
  Future<bool> healthCheck() async {
    return _serviceInstance?.healthCheck() ?? Future.value(false);
  }

  /// Speech to text (from a file)
  Future<TranscriptionResult> transcribeFile({
    required String audioFilePath,
    String? language,
    bool translate = false,
  }) async {
    if (_serviceInstance == null || !_serviceInstance!.isRunning) {
      return TranscriptionResult(
        success: false,
        error: 'whisperServiceNotRunning'.tr,
      );
    }
    
    return _serviceInstance!.transcribeFile(
      audioFilePath: audioFilePath,
      language: language,
      translate: translate,
    );
  }

  /// Speech to text (from byte data)
  Future<TranscriptionResult> transcribeBytes({
    required Uint8List audioData,
    required String fileName,
    String? language,
    bool translate = false,
  }) async {
    if (_serviceInstance == null || !_serviceInstance!.isRunning) {
      return TranscriptionResult(
        success: false,
        error: 'whisperServiceNotRunning'.tr,
      );
    }
    
    return _serviceInstance!.transcribeBytes(
      audioData: audioData,
      fileName: fileName,
      language: language,
      translate: translate,
    );
  }

  void dispose() {
    stopServer();
    _statusController.close();
    _serviceInstance?.dispose();
    _serviceInstance = null;
  }
}

/// Service start result
class WhisperStartResult {
  final bool success;
  final String? error;
  final int? port;
  final int? pid;

  const WhisperStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });
}

/// Transcription result
class TranscriptionResult {
  final bool success;
  final String? error;
  final String? text;
  final String? language;
  final double? duration;

  const TranscriptionResult({
    required this.success,
    this.error,
    this.text,
    this.language,
    this.duration,
  });
}

/// Service status
enum WhisperServerState {
  stopped,
  starting,
  running,
  error,
}

/// Service status information
class WhisperServerStatus {
  final WhisperServerState state;
  final String message;
  final int? port;
  final String? modelId;

  const WhisperServerStatus({
    required this.state,
    required this.message,
    this.port,
    this.modelId,
  });
}

enum _WStartupKind { ready, timeout, exited }

class _WStartupOutcome {
  final _WStartupKind kind;
  final int? exitCode;
  const _WStartupOutcome._(this.kind, {this.exitCode});
  static const ready = _WStartupOutcome._(_WStartupKind.ready);
  static const timeout = _WStartupOutcome._(_WStartupKind.timeout);
  factory _WStartupOutcome.exited(int code) =>
      _WStartupOutcome._(_WStartupKind.exited, exitCode: code);
}

