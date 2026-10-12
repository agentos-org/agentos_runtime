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
import '../../model/model_repository.dart' show ModelTask;
import '../process_registry.dart';
import 'server_failure_extractor.dart';

/// 单个 llama.cpp 服务实例
/// 管理一个特定类型模型的服务进程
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

  /// 是否为主动调用 stopServer 触发的退出（用于区分崩溃 / 正常停止）
  bool _stopRequested = false;
  /// 本轮连续自愈重启次数（成功稳定运行一段时间后清零）
  int _autoRestartCount = 0;
  /// 最近一次成功进入 running 状态的时刻
  DateTime? _runningSince;
  /// 最近一次启动参数，用于运行期崩溃后自愈重启
  _StartParams? _lastStartParams;

  /// 运行期非预期崩溃时最多自愈重启次数（超过则放弃并对外报错，避免无限崩溃循环）
  static const int _maxAutoRestart = 3;
  /// 持续稳定运行超过该时长后，认为已恢复，清零自愈计数
  static const Duration _autoRestartResetWindow = Duration(seconds: 60);

  LlamaServiceInstance(this.modelType);
  
  /// 当前模型别名
  String? get currentModelAlias => _currentModelAlias;

  /// 服务状态流
  Stream<LlamaServerStatus> get statusStream => _statusController.stream;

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
  /// 
  /// [mmprojPath] 多模态投影器文件路径（VLM 模型和多模态嵌入模型需要）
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
    // 如果已在运行，直接返回成功（不再自动停止）
    if (_isRunning) {
      return LlamaStartResult(
        success: true,
        port: _currentPort,
      );
    }

    // 记录本轮启动参数 + 重置主动停止标记，供运行期崩溃后自愈重启使用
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

    // 检查模型文件是否存在
    final modelFile = File(modelPath);
    if (!await modelFile.exists()) {
      return LlamaStartResult(
        success: false,
        error: 'modelFileNotExist'.trParams({'path': modelPath}),
      );
    }

    // 记录模型文件大小，用于动态计算启动超时时间
    // 大模型 + 慢速存储（如外置硬盘）加载可能远超固定 30s 超时
    int totalModelBytes = 0;
    try {
      totalModelBytes = await modelFile.length();
      if (mmprojPath != null) {
        final mmprojFile = File(mmprojPath);
        if (await mmprojFile.exists()) {
          totalModelBytes += await mmprojFile.length();
        }
      }
    } catch (_) {
      totalModelBytes = 0;
    }

    // 获取系统信息
    final systemInfo = await SystemInfoService.instance.getSystemInfo();

    // 确定二进制路径
    final binaryPath = binPath ?? await _findBinaryPath(systemInfo);
    if (binaryPath == null) {
      return LlamaStartResult(
        success: false,
        error: 'llamaServerNotFound'.tr,
      );
    }

    // 检查二进制是否存在
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return LlamaStartResult(
        success: false,
        error: 'llamaServerBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // 动态分配端口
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

    // 确定线程数
    final numThreads = threads > 0 ? threads : (systemInfo.cpuCores ~/ 2).clamp(1, 8);
    
    // 计算模型别名（去除量化后缀）
    final alias = modelAlias ?? _extractAlias(modelId);
    _currentModelAlias = alias;

    // 构建启动参数
    final args = [
      '--model', modelPath,
      '--alias', alias,
      '--port', _currentPort.toString(),
      '--host', '127.0.0.1',
      '--ctx-size', contextSize.toString(),
      '--threads', numThreads.toString(),
    ];

    // GPU 加速参数
    if (gpuLayers > 0) {
      args.addAll(['--n-gpu-layers', gpuLayers.toString()]);
    }

    // Embedding 模型需要 --embeddings 参数和足够大的 batch size
    if (modelType == ModelTask.embedding) {
      args.add('--embeddings');
      // 设置 batch size 与 context size 一致，确保能处理长文本输入
      // 默认 512 太小，会导致 "input is too large to process" 错误
      args.addAll(['-b', contextSize.toString()]);
      // 根据是否为多模态嵌入模型选择不同的 pooling 类型和启动参数：
      if (mmprojPath != null) {
        // 多模态嵌入模型（如 Qwen3-VL-Embedding）使用 last token pooling
        args.addAll(['--pooling', 'last']);
        // 跳过 warmup 以规避 llama.cpp 上游 bug（ggml-org/llama.cpp#18737）
        // qwen3vl 架构在 pooling + warmup 时会触发 tensor out of bounds 断言失败
        // 等待上游 PR #18745 合并后可移除此参数
        args.add('--no-warmup');
      } else {
        // 纯文本嵌入模型不指定 pooling，由 llama.cpp 从模型元数据自动推断。
        // 但必须同时抬高 n_ubatch（物理批）：带 pooling 的非因果嵌入要求整条序列
        // 落在同一个 ubatch 内，而 -ub 默认仅 512，且不会随 -b 提升。
        // 单段 token 数超过 512（中文文本极易触发）会导致 llama.cpp 断言/abort，
        // 在 Windows 上表现为进程崩溃退出码 0xC0000409。
        // mmproj 分支已在下方单独设置 -ub，故此处仅处理纯文本场景。
        args.addAll(['-ub', contextSize.toString()]);
      }
    }
    
    // 决策模型（/v1/systemone）：与嵌入模型同属"一次前向 + 决策头"，
    // llama-server 会根据 GGUF 元数据（{arch}.decision.type）自动启用 embedding 模式，
    // 因此不能（也不需要）传 --embeddings。
    // 但 llama-server 默认 n_batch = n_ubatch = 512，输入（state + 问题）超过 512 token
    // 会直接失败，必须把 -b/-ub 抬高到不小于上下文长度。
    // 带 mmproj 的多模态决策模型（如 Clef）图像 token 也要落在同一 ubatch 内，至少 4096。
    final isDecision = modelType == ModelTask.decision;
    if (isDecision) {
      final decisionBatch =
          mmprojPath != null && contextSize < 4096 ? 4096 : contextSize;
      args.addAll(['-b', decisionBatch.toString()]);
      args.addAll(['-ub', decisionBatch.toString()]);
    }

    // 需要 mmproj 的模型（VLM 模型、多模态嵌入模型等）
    if (mmprojPath != null) {
      final mmprojFile = File(mmprojPath);
      if (await mmprojFile.exists()) {
        args.addAll(['--mmproj', mmprojPath]);
        // 多模态模型需要较大的 ubatch 来处理图像 token
        // 图像编码后可能产生 1000+ token，需要 ubatch >= n_tokens
        // 决策模型已在上方按 max(ctx, 4096) 设置，避免重复参数覆盖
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

    // macOS Metal 加速
    if (systemInfo.isAppleSilicon && gpuLayers == 0) {
      args.addAll(['--n-gpu-layers', '999']);
    }

    _statusController.add(LlamaServerStatus(
      state: LlamaServerState.starting,
      message: 'startingModelService'.trParams({'type': modelType.localizedDisplayName}),
      modelType: modelType,
    ));

    try {
      // 验证执行权限（Unix 系统）
      if (!Platform.isWindows) {
        final stat = FileStat.statSync(binaryPath);
        final mode = stat.mode;
        // 检查是否有执行权限 (0x49 = 0111 in octal, 即 owner/group/other 的执行位)
        if ((mode & 0x49) == 0) {
          await Process.run('chmod', ['+x', binaryPath]);
        }
        
        // macOS: 移除隔离属性，避免 Gatekeeper 阻止运行
        if (Platform.isMacOS && _libraryPath != null) {
          await Process.run('xattr', ['-rd', 'com.apple.quarantine', _libraryPath!]);
        }
      }

      // 设置动态库搜索路径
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

      // 监听进程退出
      _serverProcess!.exitCode.then((code) {
        final wasRunning = _isRunning;
        _isRunning = false;
        _currentModelId = null;

        // 运行期非预期崩溃（已成功 running 且非主动停止）：
        // 1) 输出最近 stderr，便于定位原生崩溃原因（如 ubatch 越界、GPU 错误等）；
        // 2) 在有限次数内尝试自愈重启，超过上限则放弃并对外报错，避免无限崩溃循环。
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

      // 等待服务就绪或进程提前退出
      // 超时时间根据模型大小动态计算：大模型在慢速存储上加载较慢
      final startupTimeout = _computeStartupTimeout(totalModelBytes);
      _logger.fine(
        '[${modelType.displayName}] 启动超时设置为 ${startupTimeout.inSeconds}s '
        '(模型大小 ${(totalModelBytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB)',
      );
      final outcome = await _waitForServerReadyOrExit(
        timeout: startupTimeout,
      );
      
      if (outcome.kind == _StartupKind.ready) {
        // 二次检查：health check 通过但 GPU backend 可能已损坏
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
        
        // 注册进程到 ProcessRegistry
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

  /// 停止服务
  Future<void> stopServer() async {
    // 标记为主动停止，避免 exitCode 监听误判为崩溃而触发自愈重启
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
    
    // 从 ProcessRegistry 注销进程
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

  /// 是否应在运行期崩溃后自愈重启
  ///
  /// - 若上一次成功运行已持续超过 [_autoRestartResetWindow]，认为已恢复正常，先清零计数；
  /// - 仅在保存了启动参数、且连续崩溃次数未超过上限时才重启。
  bool _shouldAutoRestart() {
    final since = _runningSince;
    if (since != null &&
        DateTime.now().difference(since) >= _autoRestartResetWindow) {
      _autoRestartCount = 0;
    }
    return _lastStartParams != null && _autoRestartCount < _maxAutoRestart;
  }

  /// 使用上一次启动参数自愈重启
  Future<void> _autoRestart() async {
    final params = _lastStartParams;
    if (params == null) {
      return;
    }
    // 注销已退出进程并清空句柄，确保 startServer 重新走完整启动流程
    final deadProcess = _serverProcess;
    _serverProcess = null;
    if (deadProcess != null) {
      await ProcessRegistry.instance.unregisterProcess(deadProcess.pid);
    }
    _currentModelPath = null;

    // 端口可能尚未完全释放，稍作等待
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

  /// 查找可用端口：优先使用首选端口，被占用时由 OS 随机分配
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

  /// 尝试绑定指定端口，成功立即释放并返回 true
  Future<bool> _tryBindPort(int port) async {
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

  /// 查找 llama-server 二进制路径
  /// 
  /// Windows 上 Vulkan 版本优先，找不到则回退到普通版本
  Future<String?> _findBinaryPath(SystemInfo systemInfo) async {
    final binDir = SystemInfoService.instance.getLlamaBinaryDirectory(systemInfo);
    final binaryName = SystemInfoService.instance.getBinaryName(systemInfo);
    
    final result = await _searchBinaryInPaths(binDir, binaryName);
    if (result != null) return result;
    
    // Vulkan 版本不存在时回退到普通版本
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
      // 忽略
    }
    
    return null;
  }
  
  /// 在标准路径中搜索二进制文件
  Future<String?> _searchBinaryInPaths(String binDir, String binaryName) async {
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
  
  /// 从模型 ID 中提取别名（去除量化后缀）
  String _extractAlias(String modelId) {
    // 匹配常见的量化后缀模式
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

  /// 根据模型文件总大小动态计算启动超时时间
  ///
  /// 健康检查每 0.5s 轮询一次、就绪后立即返回，进程异常退出也会被即时捕获，
  /// 因此放宽上限不会拖慢正常启动，只是为慢速存储 / 大模型预留足够的加载时间。
  ///
  /// 公式：基础 60s + 每 GB 增加 15s，并限制在 [60s, 600s] 区间。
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
      // 检查进程是否已退出
      final exitResult = await Future.any<Object?>([
        exitFuture.then((code) => code),
        Future.delayed(const Duration(milliseconds: 500), () => null),
      ]);

      if (exitResult is int) {
        return _StartupOutcome.exited(exitResult);
      }

      // 尝试 health check
      try {
        final response = await http.get(
          Uri.parse('$apiBaseUrl/health'),
        ).timeout(const Duration(seconds: 2));

        if (response.statusCode == 200) {
          return _StartupOutcome.ready;
        }
      } catch (e) {
        // 服务还未就绪
      }
    }

    return _StartupOutcome.timeout;
  }

  void dispose() {
    stopServer();
    _statusController.close();
  }
}

/// llama.cpp 服务管理器
/// 负责启动、停止和管理本地 llama.cpp server 进程
/// 支持按模型 ID 管理多个服务实例，无数量限制
class LlamaService {
  static LlamaService? _instance;
  static LlamaService get instance => _instance ??= LlamaService._();

  LlamaService._();

  /// 按模型 ID 管理的服务实例（支持同时运行多个模型，包括同类型）
  final Map<String, LlamaServiceInstance> _instances = {};
  
  /// 全局状态流控制器
  final _statusController = StreamController<LlamaServerStatus>.broadcast();
  
  /// 全局服务状态流
  Stream<LlamaServerStatus> get statusStream => _statusController.stream;

  /// 获取指定模型 ID 的服务实例
  LlamaServiceInstance? getInstance(String modelId) => _instances[modelId];
  
  /// 获取所有正在运行的服务实例
  List<LlamaServiceInstance> get runningInstances => 
      _instances.values.where((i) => i.isRunning).toList();
  
  /// 获取指定类型所有正在运行的服务实例
  List<LlamaServiceInstance> getRunningInstancesByType(ModelTask type) =>
      _instances.values.where((i) => i.isRunning && i.modelType == type).toList();
  
  /// 检查指定模型是否在运行
  bool isModelRunning(String modelId) => _instances[modelId]?.isRunning ?? false;
  
  /// 检查指定类型是否有服务在运行
  bool isRunning(ModelTask type) => 
      _instances.values.any((i) => i.isRunning && i.modelType == type);
  
  /// 获取指定类型所有运行中的模型 ID
  List<String> getRunningModelIds(ModelTask type) {
    return _instances.values
        .where((i) => i.isRunning && i.modelType == type)
        .map((i) => i.currentModelId!)
        .toList();
  }
  
  /// 获取指定模型的端口
  int? getPortByModelId(String modelId) => _instances[modelId]?.currentPort;
  
  /// 获取指定模型的 API 基础地址
  String? getApiBaseUrlByModelId(String modelId) => _instances[modelId]?.apiBaseUrl;
  
  /// 根据模型名称/别名查找运行中的实例
  /// 
  /// OpenAI API 请求中的 model 字段可能是模型 ID 或别名
  LlamaServiceInstance? getInstanceByModelName(String modelName) {
    for (final instance in _instances.values) {
      if (!instance.isRunning) continue;
      // 匹配模型 ID 或别名
      if (instance.currentModelId == modelName || 
          instance.currentModelAlias == modelName) {
        return instance;
      }
    }
    return null;
  }
  
  /// 根据模型名称/别名查找端口
  int? getPortByModelName(String modelName) {
    return getInstanceByModelName(modelName)?.currentPort;
  }

  /// 启动指定模型服务
  /// 
  /// [modelType] 模型类型
  /// [modelPath] GGUF 模型文件路径
  /// [modelId] 模型 ID
  /// [binPath] llama-server 二进制文件路径（可选，自动检测）
  /// [port] 服务端口（可选，自动分配）
  /// [contextSize] 上下文长度，默认 4096
  /// [gpuLayers] GPU 层数，0 表示纯 CPU
  /// [mmprojPath] 多模态投影器文件路径（VLM 模型和多模态嵌入模型需要）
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
    // 如果该模型已在运行，直接返回成功
    final existing = _instances[modelId];
    if (existing != null && existing.isRunning) {
      return LlamaStartResult(
        success: true,
        port: existing.currentPort,
      );
    }
    
    // 创建新的服务实例
    final instance = LlamaServiceInstance(modelType);
    _instances[modelId] = instance;
    
    // 转发实例状态到全局状态流
    instance.statusStream.listen((status) {
      // 将 modelId 附加到状态中
      _statusController.add(LlamaServerStatus(
        state: status.state,
        message: status.message,
        port: status.port,
        modelType: status.modelType,
        modelId: modelId,
      ));
    });
    
    // 启动服务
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
  
  /// 停止指定模型的服务
  Future<void> stopServerByModelId(String modelId) async {
    final instance = _instances[modelId];
    if (instance != null) {
      await instance.stopServer();
      _instances.remove(modelId);
    }
  }
  
  /// 停止指定类型的所有服务
  Future<void> stopServerForType(ModelTask modelType) async {
    final toStop = _instances.entries
        .where((e) => e.value.modelType == modelType)
        .map((e) => e.key)
        .toList();
    for (final modelId in toStop) {
      await stopServerByModelId(modelId);
    }
  }
  
  /// 停止所有服务
  Future<void> stopAllServers() async {
    final allModelIds = _instances.keys.toList();
    for (final modelId in allModelIds) {
      await stopServerByModelId(modelId);
    }
  }
  
  /// 健康检查指定模型
  Future<bool> healthCheckByModelId(String modelId) async {
    final instance = _instances[modelId];
    return instance?.healthCheck() ?? Future.value(false);
  }
  
  /// 健康检查指定类型（第一个运行的实例）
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

/// 服务启动结果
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

/// 启动参数快照，用于运行期崩溃后自愈重启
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

/// 服务状态
enum LlamaServerState {
  stopped,
  starting,
  running,
  error,
}

/// 服务状态信息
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

