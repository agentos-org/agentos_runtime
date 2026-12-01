import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:logging/logging.dart';

import '../logging/app_logger.dart';
import '../storage/hive_storage.dart';
import '../model/model_repository.dart' show ModelTask;

/// Process type enum
enum ProcessType {
  llamaServer('llama-server', 'LLM 服务'),
  whisperServer('whisper-server', '语音识别服务'),
  ttsServer('qwen3-tts-server', '语音合成服务'),
  harnessServer('agentos-harness-server', 'Harness 服务');

  final String processName;
  final String displayName;
  
  const ProcessType(this.processName, this.displayName);
}

/// Process record information
class ProcessRecord {
  final int pid;
  final int port;
  final ProcessType processType;
  final String? modelId;
  final ModelTask? modelType;
  final DateTime startTime;
  final String appInstanceId;

  ProcessRecord({
    required this.pid,
    required this.port,
    required this.processType,
    this.modelId,
    this.modelType,
    required this.startTime,
    required this.appInstanceId,
  });

  factory ProcessRecord.fromJson(Map<String, dynamic> json) {
    return ProcessRecord(
      pid: json['pid'] as int,
      port: json['port'] as int,
      processType: ProcessType.values.firstWhere(
        (e) => e.name == json['processType'],
        orElse: () => ProcessType.llamaServer,
      ),
      modelId: json['modelId'] as String?,
      modelType: json['modelType'] != null
          ? ModelTask.values.firstWhere(
              (e) => e.name == json['modelType'],
              orElse: () => ModelTask.chat,
            )
          : null,
      startTime: DateTime.parse(json['startTime'] as String),
      appInstanceId: json['appInstanceId'] as String,
    );
  }

  Map<String, dynamic> toJson() => {
    'pid': pid,
    'port': port,
    'processType': processType.name,
    'modelId': modelId,
    'modelType': modelType?.name,
    'startTime': startTime.toIso8601String(),
    'appInstanceId': appInstanceId,
  };
}

/// Process registry
/// 
/// Manages the records of all child processes started by this app, with persistence support
/// Mainly used to clean up processes after the app exits abnormally
class ProcessRegistry {
  static final Logger _logger = AppLogger.processRegistry;
  static ProcessRegistry? _instance;
  static ProcessRegistry get instance => _instance ??= ProcessRegistry._();

  ProcessRegistry._();

  /// Unique identifier of the current app instance
  late final String _appInstanceId = _generateInstanceId();
  
  /// Process record cache
  final Map<int, ProcessRecord> _records = {};

  /// Whether it has been initialized
  bool _initialized = false;

  /// Get the app instance ID
  String get appInstanceId => _appInstanceId;

  /// Generate a unique instance ID
  String _generateInstanceId() {
    return '${DateTime.now().millisecondsSinceEpoch}_${pid}';
  }

  /// Initialize the registry
  ///
  /// Loads records from [HiveStorage.processRegistryBox]. Versions before 0.4.0 automatically write the old `~/.agentos/process_registry.json`
  /// into this Box during the MigrationRunner phase.
  Future<void> initialize() async {
    if (_initialized) return;

    try {
      if (!HiveStorage.isInitialized) {
        _logger.warning('Hive 尚未初始化，跳过进程注册表加载');
        _initialized = true;
        return;
      }
      final box = HiveStorage.processRegistryBox;
      for (final key in box.keys) {
        final raw = box.get(key);
        if (raw == null || raw.isEmpty) continue;
        try {
          final json = jsonDecode(raw) as Map<String, dynamic>;
          final record = ProcessRecord.fromJson(json);
          _records[record.pid] = record;
        } catch (e) {
          _logger.warning('解析进程记录失败（已跳过）: key=$key err=$e');
        }
      }

      _initialized = true;
    } catch (e) {
      _logger.severe('初始化失败: $e');
      _initialized = true;
    }
  }

  /// Save records to Hive
  Future<void> _saveToFile() async {
    try {
      final box = HiveStorage.processRegistryBox;
      await box.clear();
      final entries = <String, String>{
        for (final r in _records.values) r.pid.toString(): jsonEncode(r.toJson()),
      };
      if (entries.isNotEmpty) {
        await box.putAll(entries);
      }
    } catch (e) {
      _logger.severe('保存失败: $e');
    }
  }

  /// Register a process
  /// 
  /// [pid] process ID
  /// [port] service port
  /// [processType] process type
  /// [modelId] model ID (optional)
  /// [modelType] model type (optional)
  Future<void> registerProcess({
    required int pid,
    required int port,
    required ProcessType processType,
    String? modelId,
    ModelTask? modelType,
  }) async {
    await initialize();
    
    final record = ProcessRecord(
      pid: pid,
      port: port,
      processType: processType,
      modelId: modelId,
      modelType: modelType,
      startTime: DateTime.now(),
      appInstanceId: _appInstanceId,
    );
    
    _records[pid] = record;
    await _saveToFile();
    
    _logger.info('注册进程: PID=$pid, 端口=$port, 类型=${processType.displayName}');
  }

  /// Unregister a process
  /// 
  /// [pid] process ID
  Future<void> unregisterProcess(int pid) async {
    await initialize();
    
    if (_records.containsKey(pid)) {
      _records.remove(pid);
      await _saveToFile();
      _logger.info('注销进程: PID=$pid');
    }
  }

  /// Check whether the process is alive
  bool _isProcessAlive(int pid) {
    try {
      if (Platform.isWindows) {
        final result = Process.runSync('tasklist', ['/FI', 'PID eq $pid', '/NH']);
        return result.stdout.toString().contains(pid.toString());
      } else {
        // Unix: send signal 0 to check whether the process exists
        final result = Process.runSync('kill', ['-0', pid.toString()]);
        return result.exitCode == 0;
      }
    } catch (e) {
      return false;
    }
  }

  /// Terminate a process
  /// 
  /// Send SIGTERM first, then SIGKILL after waiting
  Future<bool> _killProcess(int pid, {Duration gracePeriod = const Duration(seconds: 3)}) async {
    try {
      if (Platform.isWindows) {
        final result = await Process.run('taskkill', ['/F', '/PID', pid.toString()]);
        return result.exitCode == 0;
      } else {
        // Send SIGTERM first
        Process.killPid(pid, ProcessSignal.sigterm);
        
        // Wait for the process to exit
        final endTime = DateTime.now().add(gracePeriod);
        while (DateTime.now().isBefore(endTime)) {
          await Future.delayed(const Duration(milliseconds: 100));
          if (!_isProcessAlive(pid)) {
            return true;
          }
        }
        
        // If it is still running, send SIGKILL
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (e) {
          // The process may have already exited
        }
        
        return !_isProcessAlive(pid);
      }
    } catch (e) {
      _logger.severe('终止进程失败 (PID=$pid): $e');
      return false;
    }
  }

  /// Clean up orphan processes
  /// 
  /// Check the processes in the registry and terminate leftover processes that are still running
  /// Returns: number of processes cleaned up
  Future<int> cleanupOrphanedProcesses() async {
    await initialize();
    
    int cleanedCount = 0;
    final pidsToRemove = <int>[];
    
    for (final record in _records.values.toList()) {
      // Skip the processes of the current app instance (they are running normally)
      if (record.appInstanceId == _appInstanceId) {
        continue;
      }
      
      // Check whether the process is still running
      if (_isProcessAlive(record.pid)) {
        _logger.info('发现残留进程: PID=${record.pid}, 端口=${record.port}, 类型=${record.processType.displayName}');
        
        final killed = await _killProcess(record.pid);
        if (killed) {
          _logger.info('已终止残留进程: PID=${record.pid}');
          cleanedCount++;
        } else {
          _logger.warning('无法终止进程: PID=${record.pid}');
        }
      }
      
      // Remove from the records whether or not it was terminated successfully (the process may have already exited)
      pidsToRemove.add(record.pid);
    }
    
    // Remove the handled records
    for (final pid in pidsToRemove) {
      _records.remove(pid);
    }
    
    if (pidsToRemove.isNotEmpty) {
      await _saveToFile();
    }
    
    return cleanedCount;
  }

  /// Scan and clean up leftover processes by process name (fallback mechanism)
  /// 
  /// Scan all llama-server and whisper-server processes
  /// Terminate processes occupying this app's port range
  Future<int> scanAndCleanupByProcessName() async {
    int cleanedCount = 0;
    
    // try {
    //   if (Platform.isMacOS || Platform.isLinux) {
    //     // Find all llama-server processes
    //     cleanedCount += await _cleanupProcessesByName('llama-server');
    //     cleanedCount += await _cleanupProcessesByName('llama_server');
        
    //     // Find all whisper-server processes
    //     cleanedCount += await _cleanupProcessesByName('whisper-server');
    //     cleanedCount += await _cleanupProcessesByName('whisper_server');
    //   } else if (Platform.isWindows) {
    //     cleanedCount += await _cleanupWindowsProcessesByName('llama-server.exe');
    //     cleanedCount += await _cleanupWindowsProcessesByName('whisper-server.exe');
    //   }
    // } catch (e) {
    //   print('[ProcessRegistry] Process scan failed: $e');
    // }
    
    return cleanedCount;
  }

  /// Unix: clean up by process name
  Future<int> _cleanupProcessesByName(String processName) async {
    int cleanedCount = 0;
    
    try {
      // Use pgrep to find processes
      final result = await Process.run('pgrep', ['-f', processName]);
      if (result.exitCode == 0) {
        final pids = result.stdout.toString().trim().split('\n')
            .where((s) => s.isNotEmpty)
            .map((s) => int.tryParse(s))
            .whereType<int>()
            .toList();
        
        for (final pid in pids) {
          // Exclude processes managed by the current app instance
          if (_records.containsKey(pid) && _records[pid]!.appInstanceId == _appInstanceId) {
            continue;
          }
          
          // Check whether the process is within this app's port range
          final isOurProcess = await _isProcessInOurPortRange(pid);
          if (isOurProcess) {
            _logger.info('发现残留进程 (扫描): $processName, PID=$pid');
            if (await _killProcess(pid)) {
              cleanedCount++;
              _logger.info('已终止残留进程: PID=$pid');
            }
          }
        }
      }
    } catch (e) {
      _logger.severe('清理进程失败 ($processName): $e');
    }
    
    return cleanedCount;
  }

  /// Windows: clean up by process name
  Future<int> _cleanupWindowsProcessesByName(String processName) async {
    int cleanedCount = 0;
    
    try {
      final result = await Process.run('tasklist', ['/FI', 'IMAGENAME eq $processName', '/FO', 'CSV', '/NH']);
      if (result.exitCode == 0) {
        final lines = result.stdout.toString().trim().split('\n');
        for (final line in lines) {
          if (line.isEmpty || !line.contains(processName)) continue;
          
          final parts = line.split(',');
          if (parts.length >= 2) {
            final pidStr = parts[1].replaceAll('"', '');
            final pid = int.tryParse(pidStr);
            if (pid != null) {
              // Exclude processes managed by the current app instance
              if (_records.containsKey(pid) && _records[pid]!.appInstanceId == _appInstanceId) {
                continue;
              }
              
              _logger.info('发现残留进程 (扫描): $processName, PID=$pid');
              if (await _killProcess(pid)) {
                cleanedCount++;
              }
            }
          }
        }
      }
    } catch (e) {
      _logger.severe('清理进程失败 ($processName): $e');
    }
    
    return cleanedCount;
  }

  /// Check whether the process listens on a registered port or a preferred port
  Future<bool> _isProcessInOurPortRange(int pid) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', '-P', '-n', '-p', pid.toString()]);
        if (result.exitCode == 0) {
          final output = result.stdout.toString();

          // Collect the ports to check: registered ports + preferred ports
          final portsToCheck = <int>{
            for (final r in _records.values) r.port,
            for (final t in ModelTask.values)
              if (t.preferredPort > 0) t.preferredPort,
          };
          for (final port in portsToCheck) {
            if (output.contains(':$port')) {
              return true;
            }
          }
        }
      }
    } catch (e) {
      // If detection fails, be conservative and assume it is our process
      return true;
    }
    
    return false;
  }

  /// Clean up all processes registered by the current instance
  /// 
  /// Used when the app exits normally
  Future<void> cleanupCurrentInstanceProcesses() async {
    await initialize();
    
    final currentRecords = _records.values
        .where((r) => r.appInstanceId == _appInstanceId)
        .toList();
    
    for (final record in currentRecords) {
      if (_isProcessAlive(record.pid)) {
        await _killProcess(record.pid);
      }
      _records.remove(record.pid);
    }
    
    await _saveToFile();
  }

  /// Get all process records of the current instance
  List<ProcessRecord> getCurrentInstanceRecords() {
    return _records.values
        .where((r) => r.appInstanceId == _appInstanceId)
        .toList();
  }

  /// Clear the registry
  Future<void> clear() async {
    _records.clear();
    await _saveToFile();
  }

  void dispose() {
    _records.clear();
  }
}
