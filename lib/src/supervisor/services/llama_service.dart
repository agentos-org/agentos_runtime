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
import '../../model/model_repository.dart' show ModelRepository, ModelTask;
import '../process_registry.dart';
import 'server_failure_extractor.dart';

/// A single llama.cpp service instance
/// Manages the service process of a model of one specific type
class LlamaServiceInstance {
  static final Logger _logger = AppLogger.llamaService;
  
  final ModelTask modelType;
  
  Process? _serverProcess;
  int _currentPort = 0;
  String? _currentModelPath;
  String? _currentModelId;
  String? _currentModelAlias;
  bool _isRunning = false;
  final _statusController = StreamController<LlamaServerStatus>.broadcast();
  String? _libraryPath;
  final List<String> _recentStderr = [];

  /// Whether the exit was triggered by an explicit stopServer call (used to distinguish a crash from a normal stop)
  bool _stopRequested = false;
  /// Number of consecutive self-healing restarts in this round (reset to zero after running stably for a while)
  int _autoRestartCount = 0;
  /// Time of the most recent successful entry into the running state
  DateTime? _runningSince;
  /// Parameters of the most recent start, used for self-healing restarts after a runtime crash
  _StartParams? _lastStartParams;

  /// Maximum number of self-healing restarts after an unexpected runtime crash (beyond that it gives up and reports an error externally, to avoid an endless crash loop)
  static const int _maxAutoRestart = 3;
  /// After running stably for longer than this duration, it is considered recovered and the self-healing counter is reset
  static const Duration _autoRestartResetWindow = Duration(seconds: 60);

  LlamaServiceInstance(this.modelType);
  
  /// Current model alias
  String? get currentModelAlias => _currentModelAlias;

  /// Service status stream
  Stream<LlamaServerStatus> get statusStream => _statusController.stream;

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
  /// 
  /// [mmprojPath] path of the multimodal projector file (needed by VLM models and multimodal embedding models)
  Future<LlamaStartResult> startServer({
    required String modelPath,
    required String modelId,
    String? modelAlias,
    String? binPath,
    String? mmprojPath,
    int? port,
    int contextSize = 4096,
    int gpuLayers = 0,
    int threads = 0,
  }) async {
    // If it is already running, return success directly (no longer stops automatically)
    if (_isRunning) {
      return LlamaStartResult(
        success: true,
        port: _currentPort,
      );
    }

    // Record the start parameters of this round + reset the explicit-stop flag, for self-healing restarts after a runtime crash
    _stopRequested = false;
    _lastStartParams = _StartParams(
      modelPath: modelPath,
      modelId: modelId,
      modelAlias: modelAlias,
      binPath: binPath,
      mmprojPath: mmprojPath,
      port: port,
      contextSize: contextSize,
      gpuLayers: gpuLayers,
      threads: threads,
    );

    // Check whether the model file exists
    final modelFile = File(modelPath);
    if (!await modelFile.exists()) {
      return LlamaStartResult(
        success: false,
        error: 'modelFileNotExist'.trParams({'path': modelPath}),
      );
    }

    // Record the model file size, used to compute the startup timeout dynamically
    // Loading a large model + slow storage (such as an external drive) may take far longer than a fixed 30s timeout
    int totalModelBytes = 0;
    // External PLE (engram) table stored next to the model (models split into weights + table, such as the unsloth
    // Qwen4 GGUFs). Null when the model has no such table, in which case nothing below changes.
    String? plePath;
    try {
      totalModelBytes = await modelFile.length();
      if (mmprojPath != null) {
        final mmprojFile = File(mmprojPath);
        if (await mmprojFile.exists()) {
          totalModelBytes += await mmprojFile.length();
        }
      }
      final pleCandidate = ModelRepository.plePathForModelFile(modelPath);
      final pleFile = File(pleCandidate);
      if (await pleFile.exists()) {
        plePath = pleCandidate;
        totalModelBytes += await pleFile.length();
      }
    } catch (_) {
      totalModelBytes = 0;
    }

    // Get the system information
    final systemInfo = await SystemInfoService.instance.getSystemInfo();

    // Determine the binary path
    final binaryPath = binPath ?? await _findBinaryPath(systemInfo);
    if (binaryPath == null) {
      return LlamaStartResult(
        success: false,
        error: 'llamaServerNotFound'.tr,
      );
    }

    // Check whether the binary exists
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return LlamaStartResult(
        success: false,
        error: 'llamaServerBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // Allocate a port dynamically
    if (port != null) {
      _currentPort = port;
    } else {
      final availablePort = await _findAvailablePort();
      if (availablePort == null) {
        return LlamaStartResult(
          success: false,
          error: 'noAvailablePort'.tr,
        );
      }
      _currentPort = availablePort;
    }

    // Determine the thread count
    final numThreads = threads > 0 ? threads : (systemInfo.cpuCores ~/ 2).clamp(1, 8);
    
    // Compute the model alias (with the quantization suffix removed)
    final alias = modelAlias ?? _extractAlias(modelId);
    _currentModelAlias = alias;

    // Build the start arguments
    final args = [
      '--model', modelPath,
      '--alias', alias,
      '--port', _currentPort.toString(),
      '--host', '127.0.0.1',
      '--ctx-size', contextSize.toString(),
      '--threads', numThreads.toString(),
    ];

    // GPU acceleration arguments
    if (gpuLayers > 0) {
      args.addAll(['--n-gpu-layers', gpuLayers.toString()]);
    }

    // Embedding models need the --embeddings argument and a large enough batch size
    if (modelType == ModelTask.embedding) {
      args.add('--embeddings');
      // Set the batch size equal to the context size, to make sure long text inputs can be handled
      // The default 512 is too small and causes the "input is too large to process" error
      args.addAll(['-b', contextSize.toString()]);
      // Choose a different pooling type and start arguments depending on whether it is a multimodal embedding model:
      if (mmprojPath != null) {
        // Multimodal embedding models (such as Qwen3-VL-Embedding) use last token pooling
        args.addAll(['--pooling', 'last']);
        // Skip warmup to work around an upstream llama.cpp bug (ggml-org/llama.cpp#18737)
        // The qwen3vl architecture triggers a tensor out of bounds assertion failure during pooling + warmup
        // This argument can be removed once upstream PR #18745 is merged
        args.add('--no-warmup');
      } else {
        // Text-only embedding models do not specify pooling, and llama.cpp infers it automatically from the model metadata.
        // But n_ubatch (the physical batch) must also be raised: non-causal embeddings with pooling require the whole sequence
        // to fall within a single ubatch, while -ub defaults to only 512 and does not rise with -b.
        // A single segment with more than 512 tokens (very easy to hit with Chinese text) causes a llama.cpp assertion/abort,
        // which shows up on Windows as a process crash with exit code 0xC0000409.
        // The mmproj branch sets -ub separately below, so only the text-only scenario is handled here.
        args.addAll(['-ub', contextSize.toString()]);
      }
    }
    
    // Decision models (/v1/systemone): like embedding models they belong to "one forward pass + a decision head",
    // and llama-server automatically enables embedding mode based on the GGUF metadata ({arch}.decision.type),
    // so --embeddings must not (and need not) be passed.
    // But llama-server defaults to n_batch = n_ubatch = 512, and an input (state + question) over 512 tokens
    // fails outright, so -b/-ub must be raised to no less than the context length.
    // For multimodal decision models with an mmproj (such as Clef), the image tokens must also fit in the same ubatch, at least 4096.
    final isDecision = modelType == ModelTask.decision;
    if (isDecision) {
      final decisionBatch =
          mmprojPath != null && contextSize < 4096 ? 4096 : contextSize;
      args.addAll(['-b', decisionBatch.toString()]);
      args.addAll(['-ub', decisionBatch.toString()]);
    }

    // Models that need an mmproj (VLM models, multimodal embedding models, etc.)
    if (mmprojPath != null) {
      final mmprojFile = File(mmprojPath);
      if (await mmprojFile.exists()) {
        args.addAll(['--mmproj', mmprojPath]);
        // Multimodal models need a larger ubatch to process image tokens
        // Image encoding may produce 1000+ tokens, so ubatch >= n_tokens is required
        // Decision models were already set above to max(ctx, 4096), to avoid overriding with duplicate arguments
        if (!isDecision) {
          args.addAll(['-ub', '4096']);
        }
      } else {
        final projectorKey = modelType == ModelTask.embedding ? 'multimodalProjector' : 'visionProjector';
        return LlamaStartResult(
          success: false,
          error: 'projectorFileNotExist'.trParams({'label': projectorKey.tr, 'path': mmprojPath}),
        );
      }
    }

    // Models split into "weights + external PLE table": the second GGUF holds only the per-layer embedding table.
    // The single-file name `<modelId>.gguf` does not follow llama.cpp's `-0000X-of-0000N` split naming, so the table
    // cannot be discovered automatically and must be passed explicitly with --ple (mmap + lazy loading keep the
    // table out of RAM until it is read).
    if (plePath != null) {
      args.addAll(['--ple', plePath]);
    }

    // macOS Metal acceleration
    if (systemInfo.isAppleSilicon && gpuLayers == 0) {
      args.addAll(['--n-gpu-layers', '999']);
    }

    _statusController.add(LlamaServerStatus(
      state: LlamaServerState.starting,
      message: 'startingModelService'.trParams({'type': modelType.localizedDisplayName}),
      modelType: modelType,
    ));

    try {
      // Verify execute permission (Unix systems)
      if (!Platform.isWindows) {
        final stat = FileStat.statSync(binaryPath);
        final mode = stat.mode;
        // Check for execute permission (0x49 = 0111 in octal, i.e. the execute bits of owner/group/other)
        if ((mode & 0x49) == 0) {
          await Process.run('chmod', ['+x', binaryPath]);
        }
        
        // macOS: remove the quarantine attributes to prevent Gatekeeper from blocking the run
        if (Platform.isMacOS && _libraryPath != null) {
          await Process.run('xattr', ['-rd', 'com.apple.quarantine', _libraryPath!]);
        }
      }

      // Set the dynamic library search path
      final environment = <String, String>{};
      if (_libraryPath != null) {
        if (Platform.isMacOS) {
          environment['DYLD_LIBRARY_PATH'] = _libraryPath!;
          environment['GGML_METAL_PATH_RESOURCES'] = _libraryPath!;
        } else if (Platform.isLinux) {
          environment['LD_LIBRARY_PATH'] = _libraryPath!;
        }
      }

      _serverProcess = await Process.start(
        binaryPath,
        args,
        mode: ProcessStartMode.normal,
        environment: environment.isNotEmpty ? environment : null,
        workingDirectory: _libraryPath,
      );

      _currentModelPath = modelPath;
      _currentModelId = modelId;

      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _logger.fine('[${modelType.displayName}] $data');
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _captureStderr(data);
        _logger.warning('[${modelType.displayName}] $data');
      });

      // Listen for the process exit
      _serverProcess!.exitCode.then((code) {
        final wasRunning = _isRunning;
        _isRunning = false;
        _currentModelId = null;

        // Unexpected runtime crash (already running successfully and not an explicit stop):
        // 1) output the recent stderr, to help locate the native crash cause (such as ubatch out of bounds, GPU errors, etc.);
        // 2) try a self-healing restart within a limited number of times, and give up beyond the limit and report an error externally, to avoid an endless crash loop.
        if (wasRunning && !_stopRequested) {
          final stderrDump = _recentStderr.isEmpty
              ? '(无 stderr 输出)'
              : _recentStderr.join();
          _logger.severe(
            '[${modelType.displayName}] 运行期异常退出 (exit code: $code)，最近输出:\n$stderrDump',
          );

          if (_shouldAutoRestart()) {
            _autoRestartCount++;
            _logger.warning(
              '[${modelType.displayName}] 尝试自愈重启 (第 $_autoRestartCount/$_maxAutoRestart 次)',
            );
            _statusController.add(LlamaServerStatus(
              state: LlamaServerState.starting,
              message: 'modelServiceRestarting'.trParams({'type': modelType.localizedDisplayName}),
              modelType: modelType,
            ));
            unawaited(_autoRestart());
            return;
          }

          _logger.severe(
            '[${modelType.displayName}] 连续崩溃已达上限 ($_maxAutoRestart 次)，停止自愈',
          );
          _statusController.add(LlamaServerStatus(
            state: LlamaServerState.error,
            message: 'modelServiceCrashLoop'.trParams({'type': modelType.localizedDisplayName, 'code': '$code'}),
            modelType: modelType,
          ));
          return;
        }

        _statusController.add(LlamaServerStatus(
          state: LlamaServerState.stopped,
          message: 'modelServiceStoppedWithCode'.trParams({'type': modelType.localizedDisplayName, 'code': '$code'}),
          modelType: modelType,
        ));
      });

      // Wait for the service to be ready or the process to exit early
      // The timeout is computed dynamically from the model size: large models load slowly on slow storage
      final startupTimeout = _computeStartupTimeout(totalModelBytes);
      _logger.fine(
        '[${modelType.displayName}] 启动超时设置为 ${startupTimeout.inSeconds}s '
        '(模型大小 ${(totalModelBytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB)',
      );
      final outcome = await _waitForServerReadyOrExit(
        timeout: startupTimeout,
      );
      
      if (outcome.kind == _StartupKind.ready) {
        // Double check: the health check passed but the GPU backend may be broken
        if (ServerFailureExtractor.hasCriticalGpuErrors(_recentStderr)) {
          _recentStderr.clear();
          await stopServer();
          return LlamaStartResult(
            success: false,
            error: 'serviceStartFailedWithDetails'.trParams({
              'reason': 'contextSizeTooLargeHint'.tr,
            }),
          );
        }

        _isRunning = true;
        _runningSince = DateTime.now();
        _recentStderr.clear();
        
        // Register the process in the ProcessRegistry
        await ProcessRegistry.instance.registerProcess(
          pid: _serverProcess!.pid,
          port: _currentPort,
          processType: ProcessType.llamaServer,
          modelId: modelId,
          modelType: modelType,
        );
        
        _statusController.add(LlamaServerStatus(
          state: LlamaServerState.running,
          message: 'modelServiceRunning'.trParams({'type': modelType.localizedDisplayName}),
          port: _currentPort,
          modelType: modelType,
        ));

        return LlamaStartResult(
          success: true,
          port: _currentPort,
          pid: _serverProcess!.pid,
        );
      } else if (outcome.kind == _StartupKind.exited) {
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          '[${modelType.displayName}] 服务启动失败：进程提前退出 (exit code: ${outcome.exitCode})，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return LlamaStartResult(
            success: false,
            error: 'serviceStartExitedWithCodeAndReason'.trParams({
              'code': '${outcome.exitCode}',
              'reason': reason,
            }),
          );
        }
        return LlamaStartResult(
          success: false,
          error: 'serviceStartExitedWithCode'.trParams({'code': '${outcome.exitCode}'}),
        );
      } else {
        // timeout
        final rawReason = ServerFailureExtractor.extract(_recentStderr);
        _logger.severe(
          '[${modelType.displayName}] 服务启动超时，最近输出:\n'
          '${_recentStderr.isEmpty ? '(无输出)' : _recentStderr.join()}',
        );
        _recentStderr.clear();
        await stopServer();
        if (rawReason != null) {
          final reason = ServerFailureExtractor.augmentWithUserHint(rawReason);
          return LlamaStartResult(
            success: false,
            error: 'serviceStartTimeoutWithDetails'.trParams({'reason': reason}),
          );
        }
        return LlamaStartResult(
          success: false,
          error: 'serviceStartTimeout'.tr,
        );
      }
    } catch (e) {
      _logger.severe('[${modelType.displayName}] 服务启动异常: $e');
      _statusController.add(LlamaServerStatus(
        state: LlamaServerState.error,
        message: 'serviceStartFailed'.trParams({'error': '$e'}),
        modelType: modelType,
      ));
      return LlamaStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// Stop the service
  Future<void> stopServer() async {
    // Mark as an explicit stop, so the exitCode listener does not misjudge it as a crash and trigger a self-healing restart
    _stopRequested = true;
    _autoRestartCount = 0;
    _runningSince = null;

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
    
    _statusController.add(LlamaServerStatus(
      state: LlamaServerState.stopped,
      message: 'modelServiceStopped'.trParams({'type': modelType.localizedDisplayName}),
      modelType: modelType,
    ));
  }

  /// Whether to self-heal and restart after a runtime crash
  ///
  /// - if the last successful run lasted longer than [_autoRestartResetWindow], it is considered back to normal and the counter is reset first;
  /// - restart only when the start parameters were saved and the number of consecutive crashes has not exceeded the limit.
  bool _shouldAutoRestart() {
    final since = _runningSince;
    if (since != null &&
        DateTime.now().difference(since) >= _autoRestartResetWindow) {
      _autoRestartCount = 0;
    }
    return _lastStartParams != null && _autoRestartCount < _maxAutoRestart;
  }

  /// Self-healing restart using the previous start parameters
  Future<void> _autoRestart() async {
    final params = _lastStartParams;
    if (params == null) {
      return;
    }
    // Unregister the exited process and clear the handles, so that startServer goes through the full start flow again
    final deadProcess = _serverProcess;
    _serverProcess = null;
    if (deadProcess != null) {
      await ProcessRegistry.instance.unregisterProcess(deadProcess.pid);
    }
    _currentModelPath = null;

    // The port may not be fully released yet, wait a moment
    await Future.delayed(const Duration(milliseconds: 500));

    try {
      final result = await startServer(
        modelPath: params.modelPath,
        modelId: params.modelId,
        modelAlias: params.modelAlias,
        binPath: params.binPath,
        mmprojPath: params.mmprojPath,
        port: params.port ?? _currentPort,
        contextSize: params.contextSize,
        gpuLayers: params.gpuLayers,
        threads: params.threads,
      );
      if (!result.success) {
        _logger.severe(
          '[${modelType.displayName}] 自愈重启失败: ${result.error ?? ''}',
        );
        _statusController.add(LlamaServerStatus(
          state: LlamaServerState.error,
          message: 'modelServiceRestartFailed'.trParams({
            'type': modelType.localizedDisplayName,
            'error': result.error ?? '',
          }),
          modelType: modelType,
        ));
      }
    } catch (e) {
      _logger.severe('[${modelType.displayName}] 自愈重启异常: $e');
    }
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

  /// Find an available port: use the preferred port first, and let the OS assign one at random when it is occupied
  Future<int?> _findAvailablePort() async {
    final preferred = modelType.preferredPort;
    if (await _tryBindPort(preferred)) {
      _logger.fine('为 ${modelType.displayNameCN} 分配首选端口: $preferred');
      return preferred;
    }

    _logger.fine('首选端口 $preferred 不可用，由 OS 自动分配');
    try {
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      final port = socket.port;
      await socket.close();
      _logger.fine('为 ${modelType.displayNameCN} 分配 OS 端口: $port');
      return port;
    } catch (e) {
      _logger.warning('无法分配可用端口: $e');
      return null;
    }
  }

  /// Try to bind the given port; on success release it immediately and return true
  Future<bool> _tryBindPort(int port) async {
    try {
      final socket = await ServerSocket.bind('127.0.0.1', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
    }
  }
  
  /// Find information about the process occupying the given port
  /// Returns: (pid, processName) or null
  Future<(int, String)?> _findProcessOnPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        // Use lsof to find the process occupying the port
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final pidStr = result.stdout.toString().trim().split('\n').first;
          final pid = int.tryParse(pidStr);
          if (pid != null) {
            // Get the process name
            final psResult = await Process.run('ps', ['-p', pid.toString(), '-o', 'comm=']);
            final processName = psResult.stdout.toString().trim();
            return (pid, processName);
          }
        }
      } else if (Platform.isWindows) {
        // Windows uses netstat
        final result = await Process.run('netstat', ['-ano']);
        if (result.exitCode == 0) {
          final lines = result.stdout.toString().split('\n');
          for (final line in lines) {
            if (line.contains(':$port') && line.contains('LISTENING')) {
              final parts = line.trim().split(RegExp(r'\s+'));
              if (parts.isNotEmpty) {
                final pid = int.tryParse(parts.last);
                if (pid != null) {
                  // Get the process name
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
  
  /// Try to terminate the process occupying the port
  /// Only terminate leftover processes of this app (llama-server, whisper-server)
  /// Returns: whether the termination succeeded
  Future<bool> _tryKillProcessOnPort(int port) async {
    final processInfo = await _findProcessOnPort(port);
    if (processInfo == null) {
      return false;
    }
    
    final (pid, processName) = processInfo;
    final lowerName = processName.toLowerCase();
    
    // Only terminate service processes of this app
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
        // Try SIGTERM first
        Process.killPid(pid, ProcessSignal.sigterm);
        await Future.delayed(const Duration(milliseconds: 300));
        
        // If it is still running, use SIGKILL
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (_) {
          // The process may have already exited
        }
      }
      return true;
    } catch (e) {
      _logger.severe('终止进程失败: $e');
      return false;
    }
  }

  /// Find the llama-server binary path
  /// 
  /// On Windows the Vulkan version takes priority, falling back to the normal version when not found
  Future<String?> _findBinaryPath(SystemInfo systemInfo) async {
    final binDir = SystemInfoService.instance.getLlamaBinaryDirectory(systemInfo);
    final binaryName = SystemInfoService.instance.getBinaryName(systemInfo);
    
    final result = await _searchBinaryInPaths(binDir, binaryName);
    if (result != null) return result;
    
    // Fall back to the normal version when the Vulkan version does not exist
    if (systemInfo.simdSupport.hasVulkan && binDir.contains('-vulkan')) {
      final fallbackBinDir = binDir.replaceAll('-vulkan', '');
      _logger.info('Vulkan 版本未找到，回退到: $fallbackBinDir');
      final fallbackResult = await _searchBinaryInPaths(fallbackBinDir, binaryName);
      if (fallbackResult != null) return fallbackResult;
    }
    
    try {
      final whichResult = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        [binaryName.replaceAll('.exe', '')],
      );
      if (whichResult.exitCode == 0) {
        final foundPath = whichResult.stdout.toString().trim().split('\n').first;
        _libraryPath = path.dirname(foundPath);
        return foundPath;
      }
    } catch (e) {
      // Ignore
    }
    
    return null;
  }
  
  /// Search for the binary file in the standard paths
  Future<String?> _searchBinaryInPaths(String binDir, String binaryName) async {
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
    
    possiblePaths.add(path.join(binDir, binaryName));
    
    for (final p in possiblePaths) {
      final normalizedPath = path.normalize(p);
      final file = File(normalizedPath);
      if (await file.exists()) {
        _libraryPath = path.dirname(normalizedPath);
        return normalizedPath;
      }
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
  
  /// Extract the alias from the model ID (with the quantization suffix removed)
  String _extractAlias(String modelId) {
    // Match common quantization suffix patterns
    final quantPatterns = [
      RegExp(r'[-_](q[0-9]+_[0-9a-z_]+)$', caseSensitive: false),  // -q4_k_m, _q8_0
      RegExp(r'[-_](q[0-9]+)$', caseSensitive: false),              // -q4, _q8
      RegExp(r'[-_](fp16|fp32|f16|f32)$', caseSensitive: false),   // -fp16, _f16
      RegExp(r'[-_](gguf)$', caseSensitive: false),                 // -gguf
    ];
    
    String result = modelId;
    for (final pattern in quantPatterns) {
      result = result.replaceAll(pattern, '');
    }
    return result;
  }

  void _captureStderr(String chunk) {
    _recentStderr.add(chunk);
    if (_recentStderr.length > ServerFailureExtractor.maxStderrLines) {
      _recentStderr.removeAt(0);
    }
  }

  /// Compute the startup timeout dynamically from the total model file size
  ///
  /// The health check polls every 0.5s and returns immediately once ready, and an abnormal process exit is also caught instantly,
  /// so raising the upper limit does not slow down a normal startup; it only reserves enough loading time for slow storage / large models.
  ///
  /// Formula: base 60s + 15s per GB, limited to the range [60s, 600s].
  static Duration _computeStartupTimeout(int totalBytes) {
    const baseSeconds = 60;
    const perGbSeconds = 15;
    const maxSeconds = 600;

    if (totalBytes <= 0) {
      return const Duration(seconds: baseSeconds);
    }

    final sizeGb = totalBytes / (1024 * 1024 * 1024);
    final seconds = (baseSeconds + sizeGb * perGbSeconds)
        .round()
        .clamp(baseSeconds, maxSeconds);
    return Duration(seconds: seconds);
  }

  Future<_StartupOutcome> _waitForServerReadyOrExit({
    required Duration timeout,
  }) async {
    final exitFuture = _serverProcess!.exitCode;
    final endTime = DateTime.now().add(timeout);

    while (DateTime.now().isBefore(endTime)) {
      // Check whether the process has exited
      final exitResult = await Future.any<Object?>([
        exitFuture.then((code) => code),
        Future.delayed(const Duration(milliseconds: 500), () => null),
      ]);

      if (exitResult is int) {
        return _StartupOutcome.exited(exitResult);
      }

      // Try the health check
      try {
        final response = await http.get(
          Uri.parse('$apiBaseUrl/health'),
        ).timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          return _StartupOutcome.ready;
        }
      } catch (e) {
        // The service is not ready yet
      }
    }

    return _StartupOutcome.timeout;
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}

/// llama.cpp service manager
/// Responsible for starting, stopping and managing the local llama.cpp server processes
/// Supports managing multiple service instances by model ID, with no limit on the number
class LlamaService {
  static LlamaService? _instance;
  static LlamaService get instance => _instance ??= LlamaService._();

  LlamaService._();

  /// Service instances managed by model ID (several models, including ones of the same type, can run at the same time)
  final Map<String, LlamaServiceInstance> _instances = {};
  
  /// Global status stream controller
  final _statusController = StreamController<LlamaServerStatus>.broadcast();
  
  /// Global service status stream
  Stream<LlamaServerStatus> get statusStream => _statusController.stream;

  /// Get the service instance of the given model ID
  LlamaServiceInstance? getInstance(String modelId) => _instances[modelId];
  
  /// Get all running service instances
  List<LlamaServiceInstance> get runningInstances => 
      _instances.values.where((i) => i.isRunning).toList();
  
  /// Get all running service instances of the given type
  List<LlamaServiceInstance> getRunningInstancesByType(ModelTask type) =>
      _instances.values.where((i) => i.isRunning && i.modelType == type).toList();
  
  /// Check whether the given model is running
  bool isModelRunning(String modelId) => _instances[modelId]?.isRunning ?? false;
  
  /// Check whether any service of the given type is running
  bool isRunning(ModelTask type) => 
      _instances.values.any((i) => i.isRunning && i.modelType == type);
  
  /// Get the IDs of all running models of the given type
  List<String> getRunningModelIds(ModelTask type) {
    return _instances.values
        .where((i) => i.isRunning && i.modelType == type)
        .map((i) => i.currentModelId!)
        .toList();
  }
  
  /// Get the port of the given model
  int? getPortByModelId(String modelId) => _instances[modelId]?.currentPort;
  
  /// Get the API base address of the given model
  String? getApiBaseUrlByModelId(String modelId) => _instances[modelId]?.apiBaseUrl;
  
  /// Find a running instance by model name/alias
  /// 
  /// The model field in an OpenAI API request may be a model ID or an alias
  LlamaServiceInstance? getInstanceByModelName(String modelName) {
    for (final instance in _instances.values) {
      if (!instance.isRunning) continue;
      // Match the model ID or alias
      if (instance.currentModelId == modelName || 
          instance.currentModelAlias == modelName) {
        return instance;
      }
    }
    return null;
  }
  
  /// Find the port by model name/alias
  int? getPortByModelName(String modelName) {
    return getInstanceByModelName(modelName)?.currentPort;
  }

  /// Start the service of the given model
  /// 
  /// [modelType] model type
  /// [modelPath] GGUF model file path
  /// [modelId] model ID
  /// [binPath] llama-server binary file path (optional, detected automatically)
  /// [port] service port (optional, assigned automatically)
  /// [contextSize] context length, default 4096
  /// [gpuLayers] number of GPU layers, 0 means pure CPU
  /// [mmprojPath] path of the multimodal projector file (needed by VLM models and multimodal embedding models)
  Future<LlamaStartResult> startServerForType({
    required ModelTask modelType,
    required String modelPath,
    required String modelId,
    String? modelAlias,
    String? binPath,
    String? mmprojPath,
    int? port,
    int contextSize = 4096,
    int gpuLayers = 0,
    int threads = 0,
  }) async {
    // If the model is already running, return success directly
    final existing = _instances[modelId];
    if (existing != null && existing.isRunning) {
      return LlamaStartResult(
        success: true,
        port: existing.currentPort,
      );
    }
    
    // Create a new service instance
    final instance = LlamaServiceInstance(modelType);
    _instances[modelId] = instance;
    
    // Forward the instance status to the global status stream
    instance.statusStream.listen((status) {
      // Attach the modelId to the status
      _statusController.add(LlamaServerStatus(
        state: status.state,
        message: status.message,
        port: status.port,
        modelType: status.modelType,
        modelId: modelId,
      ));
    });
    
    // Start the service
    return instance.startServer(
      modelPath: modelPath,
      modelId: modelId,
      modelAlias: modelAlias,
      binPath: binPath,
      mmprojPath: mmprojPath,
      port: port,
      contextSize: contextSize,
      gpuLayers: gpuLayers,
      threads: threads,
    );
  }
  
  /// Stop the service of the given model
  Future<void> stopServerByModelId(String modelId) async {
    final instance = _instances[modelId];
    if (instance != null) {
      await instance.stopServer();
      _instances.remove(modelId);
    }
  }
  
  /// Stop all services of the given type
  Future<void> stopServerForType(ModelTask modelType) async {
    final toStop = _instances.entries
        .where((e) => e.value.modelType == modelType)
        .map((e) => e.key)
        .toList();
    for (final modelId in toStop) {
      await stopServerByModelId(modelId);
    }
  }
  
  /// Stop all services
  Future<void> stopAllServers() async {
    final allModelIds = _instances.keys.toList();
    for (final modelId in allModelIds) {
      await stopServerByModelId(modelId);
    }
  }
  
  /// Health check the given model
  Future<bool> healthCheckByModelId(String modelId) async {
    final instance = _instances[modelId];
    return instance?.healthCheck() ?? Future.value(false);
  }
  
  /// Health check the given type (the first running instance)
  Future<bool> healthCheckForType(ModelTask modelType) async {
    final instances = getRunningInstancesByType(modelType);
    if (instances.isEmpty) return false;
    return instances.first.healthCheck();
  }

  void dispose() {
    stopAllServers();
    _statusController.close();
    for (final instance in _instances.values) {
      instance.dispose();
    }
    _instances.clear();
  }
}

/// Service start result
class LlamaStartResult {
  final bool success;
  final String? error;
  final int? port;
  final int? pid;

  const LlamaStartResult({
    required this.success,
    this.error,
    this.port,
    this.pid,
  });
}

/// Snapshot of the start parameters, used for self-healing restarts after a runtime crash
class _StartParams {
  final String modelPath;
  final String modelId;
  final String? modelAlias;
  final String? binPath;
  final String? mmprojPath;
  final int? port;
  final int contextSize;
  final int gpuLayers;
  final int threads;

  const _StartParams({
    required this.modelPath,
    required this.modelId,
    required this.modelAlias,
    required this.binPath,
    required this.mmprojPath,
    required this.port,
    required this.contextSize,
    required this.gpuLayers,
    required this.threads,
  });
}

/// Service status
enum LlamaServerState {
  stopped,
  starting,
  running,
  error,
}

/// Service status information
class LlamaServerStatus {
  final LlamaServerState state;
  final String message;
  final int? port;
  final ModelTask? modelType;
  final String? modelId;

  const LlamaServerStatus({
    required this.state,
    required this.message,
    this.port,
    this.modelType,
    this.modelId,
  });
}

enum _StartupKind { ready, timeout, exited }

class _StartupOutcome {
  final _StartupKind kind;
  final int? exitCode;
  const _StartupOutcome._(this.kind, {this.exitCode});
  static const ready = _StartupOutcome._(_StartupKind.ready);
  static const timeout = _StartupOutcome._(_StartupKind.timeout);
  factory _StartupOutcome.exited(int code) =>
      _StartupOutcome._(_StartupKind.exited, exitCode: code);
}

