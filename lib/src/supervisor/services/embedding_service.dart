import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import '../../config/api_config.dart';
import '../../host/runtime_compat.dart';
import '../../host/runtime_host.dart';
import '../../i18n/runtime_i18n.dart';
import '../../logging/app_logger.dart';

/// Embedding 服务状态
enum EmbeddingServiceState { stopped, starting, running, error }

/// Embedding 状态信息
class EmbeddingServiceStatus {
  final EmbeddingServiceState state;
  final String message;
  final int? embeddingPort;
  final int? chromaPort;
  final int? embeddingPid;
  final int? chromaPid;

  const EmbeddingServiceStatus({
    required this.state,
    required this.message,
    this.embeddingPort,
    this.chromaPort,
    this.embeddingPid,
    this.chromaPid,
  });
}

/// Embedding 启动结果
class EmbeddingServiceStartResult {
  final bool success;
  final String? error;
  final int? embeddingPort;
  final int? chromaPort;

  const EmbeddingServiceStartResult({
    required this.success,
    this.error,
    this.embeddingPort,
    this.chromaPort,
  });
}

/// Embedding 服务管理器
///
/// 统一管理 Chroma 和 lite_embeddings_server 两个进程
/// - Chroma: 向量数据库服务 (端口 8000)
/// - lite_embeddings_server: Embedding API 服务 (端口 9537)
class EmbeddingService {
  static EmbeddingService? _instance;
  static EmbeddingService get instance => _instance ??= EmbeddingService._();

  EmbeddingService._();

  static final Logger _logger = AppLogger.embeddingService;

  Process? _chromaProcess;
  Process? _embeddingProcess;
  bool _isRunning = false;
  bool _isStarting = false;
  String? _binPath;

  final int _chromaPort = ApiConfig.defaultChromaPort;
  final int _embeddingPort = ApiConfig.defaultEmbeddingPort;

  final _statusController =
      StreamController<EmbeddingServiceStatus>.broadcast();

  /// 服务状态流
  Stream<EmbeddingServiceStatus> get statusStream => _statusController.stream;

  /// 当前是否运行中
  bool get isRunning => _isRunning;

  /// 当前是否正在启动中
  bool get isStarting => _isStarting;

  /// Embedding 服务端口
  int get embeddingPort => _embeddingPort;

  /// Chroma 服务端口
  int get chromaPort => _chromaPort;

  /// Embedding 子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get embeddingPid => _embeddingProcess?.pid;

  /// Chroma 子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get chromaPid => _chromaProcess?.pid;

  /// Embedding API 基础地址
  String get apiBaseUrl => 'http://127.0.0.1:$_embeddingPort';

  /// Chroma API 基础地址
  String get chromaBaseUrl => 'http://127.0.0.1:$_chromaPort';

  void _emitStatus(EmbeddingServiceStatus status) {
    _logger.info(
      'EmbeddingService status emit: '
      'state=${status.state.name}, '
      'message=${status.message}, '
      'isRunning=$_isRunning, '
      'isStarting=$_isStarting, '
      'embeddingPort=${status.embeddingPort}, '
      'chromaPort=${status.chromaPort}, '
      'embeddingPid=${status.embeddingPid}, '
      'chromaPid=${status.chromaPid}',
    );
    _statusController.add(status);
  }

  /// 启动 Embedding 服务
  Future<EmbeddingServiceStartResult> startService() async {
    final adopted = await _adoptExistingServiceIfReady();
    if (adopted != null) return adopted;

    if (_isStarting) {
      return EmbeddingServiceStartResult(
        success: false,
        error: 'serviceAlreadyStarting'.tr,
      );
    }

    if (_isRunning) {
      await stopService();
    }

    _isStarting = true;

    final binPaths = await _findBinaryPaths();
    if (binPaths == null) {
      _isStarting = false;
      return EmbeddingServiceStartResult(
        success: false,
        error: 'embeddingServiceNotFound'.tr,
      );
    }

    final (chromaBinaryPath, embeddingBinaryPath) = binPaths;

    await _killProcessUsingPort(_chromaPort);
    await _killProcessUsingPort(_embeddingPort);

    await Future.delayed(const Duration(milliseconds: 300));

    if (!await _isPortAvailable(_chromaPort)) {
      final processInfo = await _findProcessOnPort(_chromaPort);
      String errorMsg = 'portAlreadyInUse'.trParams({'port': '$_chromaPort'});
      if (processInfo != null) {
        final (pid, processName) = processInfo;
        errorMsg +=
            '\n${'portOccupiedBy'.trParams({'name': processName, 'pid': '$pid'})}';
      }
      _isStarting = false;
      return EmbeddingServiceStartResult(success: false, error: errorMsg);
    }

    if (!await _isPortAvailable(_embeddingPort)) {
      final processInfo = await _findProcessOnPort(_embeddingPort);
      String errorMsg = 'portAlreadyInUse'.trParams({
        'port': '$_embeddingPort',
      });
      if (processInfo != null) {
        final (pid, processName) = processInfo;
        errorMsg +=
            '\n${'portOccupiedBy'.trParams({'name': processName, 'pid': '$pid'})}';
      }
      _isStarting = false;
      return EmbeddingServiceStartResult(success: false, error: errorMsg);
    }

    _emitStatus(
      EmbeddingServiceStatus(
        state: EmbeddingServiceState.starting,
        message: 'startingChroma'.tr,
      ),
    );

    try {
      if (!Platform.isWindows) {
        await _ensureExecutable(chromaBinaryPath);
        await _ensureExecutable(embeddingBinaryPath);

        if (Platform.isMacOS) {
          await Process.run('xattr', ['-cr', chromaBinaryPath]);
          await Process.run('xattr', ['-cr', embeddingBinaryPath]);
          if (_binPath != null) {
            await Process.run('xattr', ['-cr', _binPath!]);
          }
        }
      }

      // 1. 启动 Chroma
      final dataDir = await _getDataDirectory();
      final chromaDbPath = path.join(dataDir, 'chroma');
      _logger.info('Chroma 数据库路径: $chromaDbPath');

      final chromaDataDir = Directory(chromaDbPath);
      if (!await chromaDataDir.exists()) {
        await chromaDataDir.create(recursive: true);
      }

      _chromaProcess = await Process.start(chromaBinaryPath, [
        'run',
        '--host',
        '127.0.0.1',
        '--port',
        _chromaPort.toString(),
        '--path',
        chromaDbPath,
      ], mode: ProcessStartMode.normal);

      _chromaProcess!.stdout.transform(utf8.decoder).listen((data) {
        if (kDebugMode) _logger.fine('[chroma] $data');
      });

      _chromaProcess!.stderr.transform(utf8.decoder).listen((data) {
        if (kDebugMode) _logger.fine('[chroma stderr] $data');
      });

      _chromaProcess!.exitCode.then((code) {
        _logger.warning('[chroma] 进程退出，exit code: $code');
        if (_isRunning) {
          _handleChromaExit(code);
        }
      });

      // 等待 Chroma 就绪
      _emitStatus(
        EmbeddingServiceStatus(
          state: EmbeddingServiceState.starting,
          message: 'waitingChromaReady'.tr,
        ),
      );

      final chromaReady = await _waitForServiceReady(
        chromaBaseUrl,
        '/api/v2/heartbeat',
        timeout: const Duration(seconds: 60),
      );

      if (!chromaReady) {
        _emitStatus(
          EmbeddingServiceStatus(
            state: EmbeddingServiceState.error,
            message: 'chromaStartTimeout'.tr,
            chromaPort: _chromaPort,
          ),
        );
        await stopService();
        _isStarting = false;
        return EmbeddingServiceStartResult(
          success: false,
          error: 'chromaStartTimeout'.tr,
        );
      }

      // 2. 启动 Embedding Server
      _emitStatus(
        EmbeddingServiceStatus(
          state: EmbeddingServiceState.starting,
          message: 'startingEmbeddingServer'.tr,
        ),
      );

      final embeddingWorkDir = _binPath != null
          ? path.dirname(_binPath!)
          : path.dirname(embeddingBinaryPath);

      final homeDir =
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          Directory.current.path;
      final logDir =
          RuntimeEnv.serviceLogDir('embedding') ??
          path.join(homeDir, '.agentos', 'log', 'embedding');

      _embeddingProcess = await Process.start(
        embeddingBinaryPath,
        [],
        mode: ProcessStartMode.normal,
        workingDirectory: embeddingWorkDir,
        environment: {'LOG_DIR': logDir},
      );

      _embeddingProcess!.stdout.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: false);
      });

      _embeddingProcess!.stderr.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: true);
      });

      _embeddingProcess!.exitCode.then((code) {
        _logger.warning('[embedding-server] 进程退出，exit code: $code');
        if (_isRunning) {
          _handleEmbeddingExit(code);
        }
      });

      final embeddingReady = await _waitForServiceReady(
        apiBaseUrl,
        '/api/version',
        timeout: const Duration(seconds: 30),
      );

      if (embeddingReady) {
        _isRunning = true;
        _isStarting = false;
        _emitStatus(
          EmbeddingServiceStatus(
            state: EmbeddingServiceState.running,
            message: 'embeddingServiceRunning'.tr,
            embeddingPort: _embeddingPort,
            chromaPort: _chromaPort,
            embeddingPid: _embeddingProcess!.pid,
            chromaPid: _chromaProcess!.pid,
          ),
        );

        return EmbeddingServiceStartResult(
          success: true,
          embeddingPort: _embeddingPort,
          chromaPort: _chromaPort,
        );
      } else {
        _emitStatus(
          EmbeddingServiceStatus(
            state: EmbeddingServiceState.error,
            message: 'embeddingServerStartTimeout'.tr,
            embeddingPort: _embeddingPort,
            chromaPort: _chromaPort,
          ),
        );
        await stopService();
        _isStarting = false;
        return EmbeddingServiceStartResult(
          success: false,
          error: 'embeddingServerStartTimeout'.tr,
        );
      }
    } catch (e) {
      _isStarting = false;
      _emitStatus(
        EmbeddingServiceStatus(
          state: EmbeddingServiceState.error,
          message: 'serviceStartFailed'.trParams({'error': '$e'}),
        ),
      );
      return EmbeddingServiceStartResult(
        success: false,
        error: 'serviceStartFailed'.trParams({'error': '$e'}),
      );
    }
  }

  /// 处理 Chroma 异常退出
  void _handleChromaExit(int code) {
    _isRunning = false;
    _emitStatus(
      EmbeddingServiceStatus(
        state: EmbeddingServiceState.error,
        message: 'chromaAbnormalExit'.trParams({'code': '$code'}),
      ),
    );
    _embeddingProcess?.kill(ProcessSignal.sigterm);
  }

  /// 处理 Embedding Server 异常退出
  void _handleEmbeddingExit(int code) {
    _isRunning = false;
    _emitStatus(
      EmbeddingServiceStatus(
        state: EmbeddingServiceState.stopped,
        message: 'embeddingServerStopped'.trParams({'code': '$code'}),
      ),
    );
  }

  /// 停止服务
  Future<void> stopService() async {
    // 1. 先停止 Embedding Server
    if (_embeddingProcess != null) {
      _embeddingProcess!.kill(ProcessSignal.sigterm);
      try {
        await _embeddingProcess!.exitCode.timeout(const Duration(seconds: 5));
      } catch (e) {
        _embeddingProcess!.kill(ProcessSignal.sigkill);
      }
      _embeddingProcess = null;
    }

    // 2. 再停止 Chroma
    if (_chromaProcess != null) {
      _chromaProcess!.kill(ProcessSignal.sigterm);
      try {
        await _chromaProcess!.exitCode.timeout(const Duration(seconds: 5));
      } catch (e) {
        _chromaProcess!.kill(ProcessSignal.sigkill);
      }
      _chromaProcess = null;
    }

    // 3. 清理所有占用端口的进程
    await _killProcessUsingPort(_embeddingPort);
    await _killProcessUsingPort(_chromaPort);

    _isRunning = false;

    _emitStatus(
      EmbeddingServiceStatus(
        state: EmbeddingServiceState.stopped,
        message: 'embeddingServiceStopped'.tr,
      ),
    );
  }

  /// 健康检查
  Future<bool> healthCheck() async {
    if (!_isRunning) return false;

    try {
      final response = await http
          .get(Uri.parse('$apiBaseUrl/api/version'))
          .timeout(const Duration(seconds: 5));

      return response.statusCode == 200 || response.statusCode == 404;
    } catch (e) {
      return false;
    }
  }

  Future<EmbeddingServiceStartResult?> _adoptExistingServiceIfReady() async {
    final chromaReady = await _probeServiceReady(
      chromaBaseUrl,
      '/api/v2/heartbeat',
    );
    final embeddingReady = await _probeServiceReady(apiBaseUrl, '/api/version');
    if (!chromaReady || !embeddingReady) return null;

    _logger.info('检测到已存在的 embedding/chroma 实例，直接接管状态');
    _chromaProcess = null;
    _embeddingProcess = null;
    _isStarting = false;
    _isRunning = true;
    _emitStatus(
      EmbeddingServiceStatus(
        state: EmbeddingServiceState.running,
        message: 'embeddingServiceRunning'.tr,
        embeddingPort: _embeddingPort,
        chromaPort: _chromaPort,
      ),
    );
    return EmbeddingServiceStartResult(
      success: true,
      embeddingPort: _embeddingPort,
      chromaPort: _chromaPort,
    );
  }

  Future<bool> _probeServiceReady(String baseUrl, String healthPath) async {
    try {
      final response = await http
          .get(Uri.parse('$baseUrl$healthPath'))
          .timeout(const Duration(seconds: 2));
      return response.statusCode == 200 ||
          response.statusCode == 204 ||
          response.statusCode == 404;
    } catch (_) {
      return false;
    }
  }

  /// 获取数据存储目录
  Future<String> _getDataDirectory() async {
    final homeDir =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    final dataDir = path.join(homeDir, '.agentos', 'data', 'embedding');

    final dir = Directory(dataDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    return dataDir;
  }

  /// 确保文件具有执行权限
  Future<void> _ensureExecutable(String filePath) async {
    final stat = FileStat.statSync(filePath);
    final mode = stat.mode;
    if ((mode & 0x49) == 0) {
      await Process.run('chmod', ['+x', filePath]);
    }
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

  /// 终止占用指定端口的进程
  Future<void> _killProcessUsingPort(int port) async {
    try {
      _logger.fine('检查端口 $port 是否被占用...');

      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', ':$port', '-t']);
        if (result.exitCode == 0) {
          final output = result.stdout.toString().trim();
          if (output.isEmpty) {
            return;
          }

          final pids = output.split('\n').where((s) => s.isNotEmpty).toSet();
          final selfPid = pid;
          for (final pidStr in pids) {
            final targetPid = int.tryParse(pidStr);
            if (targetPid != null) {
              if (targetPid == selfPid) {
                _logger.fine('跳过当前进程 PID: $targetPid');
                continue;
              }
              _logger.warning('检测到端口 $port 被占用，正在终止进程 PID: $targetPid');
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
          final selfPid = pid.toString();
          for (final line in lines) {
            if (line.contains(':$port') && line.contains('LISTENING')) {
              final parts = line.trim().split(RegExp(r'\s+'));
              if (parts.isNotEmpty && parts.last != selfPid) {
                pidsToKill.add(parts.last);
              }
            }
          }

          for (final pidStr in pidsToKill) {
            _logger.warning('检测到端口 $port 被占用，正在终止进程 PID: $pidStr');
            await Process.run('taskkill', ['/F', '/PID', pidStr]);
            _logger.info('已终止进程 PID: $pidStr');
          }
        }
      }
    } catch (e) {
      _logger.severe('清理端口时发生错误: $e');
    }
  }

  /// 查找占用指定端口的进程信息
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
      _logger.severe('查找端口占用进程失败: $e');
    }
    return null;
  }

  /// 查找二进制文件路径
  /// 返回 (chromaBinaryPath, embeddingBinaryPath)
  Future<(String, String)?> _findBinaryPaths() async {
    final platformInfo = _detectPlatform();
    if (platformInfo == null) {
      return null;
    }

    final chromaBinaryName = Platform.isWindows ? 'chroma.exe' : 'chroma';
    final embeddingBinaryName = Platform.isWindows ? 'server.exe' : 'server';
    const binDir = 'embedding';

    final possiblePaths = <String>[];

    final executableDir = path.dirname(Platform.resolvedExecutable);
    // 宿主注入的查找根目录（嵌入式部署等，优先级最高）
    if (RuntimeEnv.isBound) {
      for (final root in RuntimeEnv.binSearchPaths) {
        possiblePaths.add(path.join(root, 'bin', binDir, platformInfo));
        possiblePaths.add(path.join(root, binDir, platformInfo));
      }
    }

    possiblePaths.add(path.join(executableDir, 'bin', binDir, platformInfo));
    possiblePaths.add(
      path.join(executableDir, 'data', 'bin', binDir, platformInfo),
    );
    possiblePaths.add(
      path.join(executableDir, '..', 'Resources', 'bin', binDir, platformInfo),
    );

    final devBinPath = _findDevBinaryPath(binDir, platformInfo);
    if (devBinPath != null) {
      possiblePaths.add(devBinPath);
    }

    final homeDir =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    if (homeDir.isNotEmpty) {
      possiblePaths.add(
        path.join(homeDir, '.agentos', 'bin', binDir, platformInfo),
      );
    }

    for (final p in possiblePaths) {
      final normalizedPath = path.normalize(p);
      final embeddingPath = path.join(normalizedPath, embeddingBinaryName);
      final chromaPath = path.join(normalizedPath, chromaBinaryName);

      if (File(embeddingPath).existsSync() && File(chromaPath).existsSync()) {
        _binPath = normalizedPath;
        _logger.info('找到二进制文件目录: $normalizedPath');
        return (chromaPath, embeddingPath);
      }
    }

    _logger.warning('未找到二进制文件，尝试路径: $possiblePaths');
    return null;
  }

  /// 检测当前平台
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

  /// 查找开发环境二进制路径
  String? _findDevBinaryPath(String binDir, String platformInfo) {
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
        );
        if (Directory(binPath).existsSync()) {
          return binPath;
        }
      }
    }

    final fallbackPaths = [
      path.join(Directory.current.path, 'assets', 'bin', binDir, platformInfo),
      path.join(
        Directory.current.path,
        '..',
        'assets',
        'bin',
        binDir,
        platformInfo,
      ),
      path.join(
        Directory.current.path,
        '..',
        '..',
        'assets',
        'bin',
        binDir,
        platformInfo,
      ),
    ];

    for (final p in fallbackPaths) {
      if (Directory(p).existsSync()) {
        return path.normalize(p);
      }
    }

    return null;
  }

  /// 查找项目根目录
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

  /// 等待服务就绪
  Future<bool> _waitForServiceReady(
    String baseUrl,
    String healthPath, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final endTime = DateTime.now().add(timeout);
    var retryCount = 0;

    while (DateTime.now().isBefore(endTime)) {
      try {
        final response = await http
            .get(Uri.parse('$baseUrl$healthPath'))
            .timeout(const Duration(seconds: 2));

        if (response.statusCode == 200 || response.statusCode == 404) {
          _logger.info('服务就绪: $baseUrl (检查 ${retryCount + 1} 次)');
          return true;
        }
      } catch (e) {
        _logger.fine(
          '服务未就绪: $baseUrl (${e.runtimeType}: $e), 检查 ${retryCount + 1} 次',
        );
      }

      retryCount++;
      await Future.delayed(const Duration(seconds: 3));
    }

    _logger.warning('服务启动超时: $baseUrl (检查 $retryCount 次)');
    return false;
  }

  void _routeProcessLog(String data, {required bool isError}) {
    // 逐行路由子进程输出：正常输出记为 FINE、错误输出记为 WARNING，
    // 供活动监视器按级别筛选（此前非调试构建会直接丢弃正常输出，
    // 导致 liteagent / opentool / 嵌入 等分类收不到应有日志）。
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
    stopService();
    _statusController.close();
  }
}
