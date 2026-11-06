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

/// LiteAgent 服务状态
enum AgentServerState { stopped, starting, running, error }

/// LiteAgent 状态信息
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

/// LiteAgent 启动结果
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

/// LiteAgent 服务管理器
///
/// 负责启动、停止和管理本地 LiteAgent 进程
/// 端口固定为 9527（通过 config.json 配置）
class AgentServerService {
  static AgentServerService? _instance;
  static AgentServerService get instance =>
      _instance ??= AgentServerService._();

  AgentServerService._();

  static final Logger _logger = AppLogger.agentServer;

  Process? _serverProcess;
  bool _isRunning = false;
  String? _libraryPath;

  // 固定端口（与 config.json 保持一致）
  static const int defaultPort = 9527;
  final int _currentPort = defaultPort;

  final _statusController = StreamController<AgentServerStatus>.broadcast();

  /// 服务状态流
  Stream<AgentServerStatus> get statusStream => _statusController.stream;

  /// 当前是否运行中
  bool get isRunning => _isRunning;

  /// 当前端口
  int get currentPort => _currentPort;

  /// 当前子进程 PID（未运行时为 null），供监控/资源采样使用
  int? get pid => _serverProcess?.pid;

  /// API 基础地址
  String get apiBaseUrl => 'http://127.0.0.1:$_currentPort';

  /// 启动 LiteAgent
  Future<AgentServerStartResult> startServer() async {
    // 如果已在运行，先停止
    if (_isRunning) {
      await stopServer();
    }

    // 查找二进制文件路径
    final binaryPath = await _findBinaryPath();
    if (binaryPath == null) {
      return AgentServerStartResult(
        success: false,
        error: 'liteAgentNotFound'.tr,
      );
    }

    // 检查二进制是否存在
    final binaryFile = File(binaryPath);
    if (!await binaryFile.exists()) {
      return AgentServerStartResult(
        success: false,
        error: 'liteAgentBinaryNotExist'.trParams({'path': binaryPath}),
      );
    }

    // 启动前先清理端口占用（与 lite_player_core 一致）
    await _killProcessUsingPort(_currentPort);

    // 等待端口释放
    await Future.delayed(const Duration(milliseconds: 300));

    // 检查端口是否可用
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
      // 验证执行权限（Unix 系统）
      if (!Platform.isWindows) {
        final stat = FileStat.statSync(binaryPath);
        final mode = stat.mode;
        if ((mode & 0x49) == 0) {
          await Process.run('chmod', ['+x', binaryPath]);
        }

        // macOS: 移除隔离属性（quarantine + provenance），避免 Gatekeeper 阻止运行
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

      // 工作目录设置为 agent_server 目录（config.json 所在目录）
      // agent_server 会从 bin/config.json 相对路径加载配置
      final workingDir = _libraryPath != null
          ? path.dirname(_libraryPath!)
          : null;

      _logger.info('启动 agent_server: $binaryPath');
      _logger.info('工作目录: $workingDir');
      _logger.info('数据库路径: $dbPath');
      _logger.info('环境变量: $environment');

      // 启动进程
      _serverProcess = await Process.start(
        binaryPath,
        [],
        mode: ProcessStartMode.normal,
        environment: environment,
        workingDirectory: workingDir,
      );

      _logger.info('agent_server 进程已启动, PID: ${_serverProcess!.pid}');

      // 监听进程输出，按来源分发到不同 Logger
      _serverProcess!.stdout.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: false);
      });

      _serverProcess!.stderr.transform(utf8.decoder).listen((data) {
        _routeProcessLog(data, isError: true);
      });

      // 监听进程退出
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

      // 等待服务就绪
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

  /// 停止服务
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

  /// 健康检查
  Future<bool> healthCheck() async {
    if (!_isRunning) return false;

    try {
      // Agent Server 的健康检查端点是 /api/v1/version
      final response = await http
          .get(Uri.parse('$apiBaseUrl/api/v1/version'))
          .timeout(const Duration(seconds: 5));

      return response.statusCode == 200;
    } catch (e) {
      // 尝试根路径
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

  /// 终止占用指定端口的进程（启动前主动清理）
  Future<void> _killProcessUsingPort(int port) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        // 使用 lsof 查找占用端口的进程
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

  /// 检查端口是否可用
  Future<bool> _checkPortAvailable() async {
    // 检查端口是否可用（使用 0.0.0.0 与 agent_server 绑定地址一致）
    if (await _isPortAvailable(_currentPort)) {
      return true;
    }

    // 端口仍被占用，再次尝试释放
    _logger.info('端口 $_currentPort 仍被占用，再次尝试释放...');

    await _killProcessUsingPort(_currentPort);
    await Future.delayed(const Duration(milliseconds: 500));

    return await _isPortAvailable(_currentPort);
  }

  /// 检查端口是否可用
  Future<bool> _isPortAvailable(int port) async {
    try {
      // 使用 0.0.0.0 绑定，与 agent_server 一致
      final socket = await ServerSocket.bind('0.0.0.0', port);
      await socket.close();
      return true;
    } catch (e) {
      return false;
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
      _logger.warning('查找端口占用进程失败: $e');
    }
    return null;
  }

  /// 查找 LiteAgent 二进制路径
  Future<String?> _findBinaryPath() async {
    final platformInfo = _detectPlatform();
    if (platformInfo == null) {
      return null;
    }

    final binaryName = Platform.isWindows ? 'server.exe' : 'server';
    final binDir = 'agent_server';

    final possiblePaths = <String>[];

    // 宿主注入的查找根目录（嵌入式部署等，优先级最高）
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

    // 打包后的路径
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

    // 开发环境路径
    final devBinPath = _findDevBinaryPath(binDir, platformInfo, binaryName);
    if (devBinPath != null) {
      possiblePaths.add(devBinPath);
    }

    // 用户目录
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
        // liteagent_server 已移除 llamadart，dart build cli 不再产出 lib 目录，
        // 缺少 lib 属于正常 bundle，不能据此拒绝启动 agent_server。
        _logger.fine(
          'agent_server bundle 不含 lib 目录（无需 native library）: $bundleDir',
        );
      }
    }

    _libraryPath = path.dirname(resolvedPath);
    return resolvedPath;
  }

  /// 按优先级从候选路径中选出第一个存在的 agent_server 可执行文件
  ///
  /// `bundle/bin/server(.exe)` 布局不再要求同级存在 `bundle/lib`：
  /// 当前 liteagent_server 只依赖 sqlite3（Windows 回落到 winsqlite3.dll），
  /// `dart build cli` 产出的 bundle 没有 lib 目录，构建脚本也将其视为正常。
  /// 若在此强制要求 lib，会把新打包的 agent_server 误判为不完整而不启动，
  /// 导致 9527 无监听、AgentKit initSession 返回 502（连接被拒绝）。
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
  Future<bool> _waitForServerReady({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final endTime = DateTime.now().add(timeout);
    var retryCount = 0;

    while (DateTime.now().isBefore(endTime)) {
      // 检查进程是否还存活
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
    stopServer();
    _statusController.close();
  }
}
