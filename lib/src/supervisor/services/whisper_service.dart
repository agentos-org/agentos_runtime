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
import '../../system/system_info_service.dart';
import '../process_registry.dart';
import 'server_failure_extractor.dart';

/// Whisper 服务实例
/// 管理 whisper.cpp server 进程，用于语音识别 (ASR)
class WhisperServiceInstance {
  static final Logger _logger = AppLogger.whisperService;
  
  Process? _serverProcess;
  /// 固定端口：52050（与 ModelTask.asr 一致）
  int _currentPort = 52050;
  String? _currentModelPath;
  String? _currentModelId;
  bool _isRunning = false;
  final _statusController = StreamController<WhisperServerStatus>.broadcast();
  String? _libraryPath;
  final List<String> _recentStderr = [];

  /// 服务状态流
  Stream<WhisperServerStatus> get statusStream => _statusController.stream;

  /// 当前是否运行中
  bool get isRunning => _isRunning;

  /// 当前端口
  int get currentPort => _currentPort;

  /// 当前模型路径
  String? get currentModelPath => _currentModelPath;
  
  /// 当前模型 ID
  String? get currentModelId => _currentModelId;

  /// 当前子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get pid => _serverProcess?.pid;

  /// API 基础地址
  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// 启动服务
  Future<WhisperStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    // 如果已在运行，先停止
    if (_isRunning) {
      await stopServer();
    }

    // 检查模型文件是否存在
    final modelFile = File(modelPath);
    if (!await modelFile.exists()) {
      return WhisperStartResult(
        success: false,
        error: 'modelFileNotExist'.trParams({'path': modelPath}),
      );
    }

    // 获取系统信息
    final systemInfo = await SystemInfoService.instance.getSystemInfo();

    // 确定二进制路径
    final binaryPath = binPath ?? await _findBinaryPath(systemInfo);
    if (binaryPath == null) {
      return WhisperStartResult(
        success: false,
        error: 'whisperServerNotFound'.tr,
      );
    }

    // 检查二进制是否存在
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return WhisperStartResult(
        success: false,
        error: 'whisperServerBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // 使用固定端口（或指定端口）
    if (port != null) {
      _currentPort = port;
    } else {
      // 检查固定端口是否可用（会自动尝试释放残留进程）
      final availablePort = await _checkPortAvailable();
      if (availablePort == null) {
        // 获取占用进程信息，提供更详细的错误提示
        final processInfo = await _findProcessOnPort(52050);
        String errorMsg = 'portAlreadyInUse'.trParams({'port': '52050'});
        if (processInfo != null) {
          final (pid, processName) = processInfo;
          errorMsg += '\n${'portOccupiedBy'.trParams({'name': processName, 'pid': '$pid'})}';
        } else {
          errorMsg += '\n${'pleaseClosePortProgram'.tr}';
        }
        return WhisperStartResult(
          success: false,
          error: errorMsg,
        );
      }
      _currentPort = availablePort;
    }

    // 确定线程数
    final numThreads = threads > 0 ? threads : (systemInfo.cpuCores ~/ 2).clamp(1, 8);

    // 检查内置 ffmpeg 是否存在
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

    // 构建启动参数
    final args = [
      '--model', modelPath,
      '--port', _currentPort.toString(),
      '--host', '127.0.0.1',
      '--threads', numThreads.toString(),
      // 使用 OpenAI 兼容的 API 路径
      '--inference-path', '/v1/audio/transcriptions',
      // 启用 ffmpeg 转换以支持更多音频格式
      '--convert',
    ];

    _statusController.add(WhisperServerStatus(
      state: WhisperServerState.starting,
      message: 'startingWhisperService'.tr,
    ));

    try {
      // 验证执行权限（Unix 系统）
      if (!Platform.isWindows) {
        for (final bin in [binaryPath, ffmpegPath!]) {
          final stat = FileStat.statSync(bin);
          if ((stat.mode & 0x49) == 0) {
            await Process.run('chmod', ['+x', bin]);
          }
        }
        
        // macOS: 移除隔离属性（quarantine + provenance），避免 Gatekeeper 阻止运行
        if (Platform.isMacOS) {
          await Process.run('xattr', ['-cr', binaryPath]);
          if (_libraryPath != null) {
            await Process.run('xattr', ['-cr', _libraryPath!]);
          }
        }
      }

      // 构建完全隔离的环境变量，不继承父进程环境，避免使用宿主机的 ffmpeg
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

      // 监听进程输出
      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _logger.fine(data);
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _captureStderr(data);
        _logger.warning(data);
      });

      // 监听进程退出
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

      // 等待服务就绪或进程提前退出
      final outcome = await _waitForServerReadyOrExit(
        timeout: const Duration(seconds: 60),
      );
      
      if (outcome.kind == _WStartupKind.ready) {
        _isRunning = true;
        _recentStderr.clear();
        
        // 注册进程到 ProcessRegistry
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

  /// 停止服务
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
    
    // 从 ProcessRegistry 注销进程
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

  /// 健康检查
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

  /// 语音转文字（从文件）
  /// 
  /// [audioFilePath] 音频文件路径（支持 wav, mp3, m4a 等格式）
  /// [language] 语言代码（如 'zh', 'en'，留空自动检测）
  /// [translate] 是否翻译为英文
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

  /// 语音转文字（从字节数据）
  /// 
  /// [audioData] 音频数据
  /// [fileName] 文件名（用于确定格式）
  /// [language] 语言代码
  /// [translate] 是否翻译为英文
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
      // 构建 multipart 请求（使用 OpenAI 兼容的端点）
      final uri = Uri.parse('$apiBaseUrl/v1/audio/transcriptions');
      final request = http.MultipartRequest('POST', uri);
      
      // 添加音频文件
      request.files.add(http.MultipartFile.fromBytes(
        'file',
        audioData,
        filename: fileName,
      ));
      
      // 添加参数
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

  /// 检查固定端口是否可用，如果被占用则尝试释放
  /// 
  /// Whisper 服务使用固定端口 52050，便于本地和局域网访问
  /// 如果端口被本应用的残留进程占用，会自动尝试终止
  /// 返回: 端口号（可用）或 null（不可用且无法释放）
  Future<int?> _checkPortAvailable() async {
    const port = 52050; // 与 ModelTask.asr.defaultPort 一致
    
    // 首先检查端口是否可用
    if (await _isPortAvailable(port)) {
      return port;
    }
    
    // 端口被占用，尝试查找并终止占用进程
    _logger.info('端口 $port 被占用，尝试释放...');
    
    final killed = await _tryKillProcessOnPort(port);
    if (killed) {
      // 等待进程完全退出
      await Future.delayed(const Duration(milliseconds: 500));
      
      // 再次检查端口是否可用
      if (await _isPortAvailable(port)) {
        _logger.info('端口 $port 已成功释放');
        return port;
      }
    }
    
    // 无法释放端口
    return null;
  }
  
  /// 检查端口是否可用
  Future<bool> _isPortAvailable(int port) async {
    try {
      final socket = await ServerSocket.bind('127.0.0.1', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }
  
  /// 查找占用指定端口的进程信息
  /// 返回: (pid, processName) 或 null
  Future<(int, String)?> _findProcessOnPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        // 使用 lsof 查找占用端口的进程
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final pidStr = result.stdout.toString().trim().split('\n').first;
          final pid = int.tryParse(pidStr);
          if (pid != null) {
            // 获取进程名
            final psResult = await Process.run('ps', ['-p', pid.toString(), '-o', 'comm=']);
            final processName = psResult.stdout.toString().trim();
            return (pid, processName);
          }
        }
      } else if (Platform.isWindows) {
        // Windows 使用 netstat
        final result = await Process.run('netstat', ['-ano']);
        if (result.exitCode == 0) {
          final lines = result.stdout.toString().split('\n');
          for (final line in lines) {
            if (line.contains(':$port') && line.contains('LISTENING')) {
              final parts = line.trim().split(RegExp(r'\s+'));
              if (parts.isNotEmpty) {
                final pid = int.tryParse(parts.last);
                if (pid != null) {
                  // 获取进程名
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
  
  /// 尝试终止占用端口的进程
  /// 只终止本应用的残留进程（llama-server, whisper-server）
  /// 返回: 是否成功终止
  Future<bool> _tryKillProcessOnPort(int port) async {
    final processInfo = await _findProcessOnPort(port);
    if (processInfo == null) {
      return false;
    }
    
    final (pid, processName) = processInfo;
    final lowerName = processName.toLowerCase();
    
    // 只终止本应用的服务进程
    final isOurProcess = lowerName.contains('llama-server') || 
                         lowerName.contains('llama_server') ||
                         lowerName.contains('whisper-server') ||
                         lowerName.contains('whisper_server');
    
    if (!isOurProcess) {
      _logger.warning('端口 $port 被其他程序占用: $processName (PID: $pid)');
      return false;
    }
    
    _logger.info('发现残留进程: $processName (PID: $pid)，正在终止...');
    
    try {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/F', '/PID', pid.toString()]);
      } else {
        // 先尝试 SIGTERM
        Process.killPid(pid, ProcessSignal.sigterm);
        await Future.delayed(const Duration(milliseconds: 300));
        
        // 如果还在运行，使用 SIGKILL
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (_) {
          // 进程可能已经退出
        }
      }
      return true;
    } catch (e) {
      _logger.severe('终止进程失败: $e');
      return false;
    }
  }

  /// 查找 whisper-server 二进制路径
  Future<String?> _findBinaryPath(SystemInfo systemInfo) async {
    final binDir = SystemInfoService.instance.getWhisperBinaryDirectory(systemInfo);
    final binaryName = SystemInfoService.instance.getWhisperBinaryName(systemInfo);
    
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
      // 忽略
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
        // 服务还未就绪
      }
    }

    return _WStartupOutcome.timeout;
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}

/// Whisper 服务管理器
/// 负责启动、停止和管理 whisper.cpp server 进程
class WhisperService {
  static WhisperService? _instance;
  static WhisperService get instance => _instance ??= WhisperService._();

  WhisperService._();

  /// 服务实例
  WhisperServiceInstance? _serviceInstance;
  
  /// 全局状态流控制器
  final _statusController = StreamController<WhisperServerStatus>.broadcast();
  
  /// 全局服务状态流
  Stream<WhisperServerStatus> get statusStream => _statusController.stream;

  /// 获取服务实例
  WhisperServiceInstance? get serviceInstance => _serviceInstance;
  
  /// 当前是否运行中
  bool get isRunning => _serviceInstance?.isRunning ?? false;
  
  /// 当前运行的模型 ID
  String? get runningModelId => _serviceInstance?.currentModelId;
  
  /// 当前端口
  int? get currentPort => _serviceInstance?.currentPort;

  /// 当前子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get pid => _serviceInstance?.pid;
  
  /// API 基础地址
  String? get apiBaseUrl => _serviceInstance?.apiBaseUrl;

  /// 启动 Whisper 服务
  /// 
  /// [modelPath] Whisper GGML 模型文件路径
  /// [modelId] 模型 ID
  /// [binPath] whisper-server 二进制文件路径（可选，自动检测）
  /// [port] 服务端口（可选，自动分配）
  /// [threads] 线程数（0 表示自动）
  Future<WhisperStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? binPath,
    int? port,
    int threads = 0,
  }) async {
    // 获取或创建服务实例
    _serviceInstance ??= WhisperServiceInstance();
    
    // 转发实例状态到全局状态流
    _serviceInstance!.statusStream.listen((status) {
      _statusController.add(status);
    });
    
    // 启动服务
    return _serviceInstance!.startServer(
      modelPath: modelPath,
      modelId: modelId,
      binPath: binPath,
      port: port,
      threads: threads,
    );
  }
  
  /// 停止服务
  Future<void> stopServer() async {
    if (_serviceInstance != null) {
      await _serviceInstance!.stopServer();
    }
  }
  
  /// 健康检查
  Future<bool> healthCheck() async {
    return _serviceInstance?.healthCheck() ?? Future.value(false);
  }

  /// 语音转文字（从文件）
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

  /// 语音转文字（从字节数据）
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

/// 服务启动结果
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

/// 转录结果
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

/// 服务状态
enum WhisperServerState {
  stopped,
  starting,
  running,
  error,
}

/// 服务状态信息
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

