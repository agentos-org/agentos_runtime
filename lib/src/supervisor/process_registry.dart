import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:logging/logging.dart';

import '../logging/app_logger.dart';
import '../storage/hive_storage.dart';
import '../model/model_repository.dart' show ModelTask;

/// 进程类型枚举
enum ProcessType {
  llamaServer('llama-server', 'LLM 服务'),
  whisperServer('whisper-server', '语音识别服务'),
  ttsServer('qwen3-tts-server', '语音合成服务'),
  harnessServer('agentos-harness-server', 'Harness 服务');

  final String processName;
  final String displayName;
  
  const ProcessType(this.processName, this.displayName);
}

/// 进程记录信息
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

/// 进程注册表
/// 
/// 管理所有由本应用启动的子进程记录，支持持久化
/// 主要用于处理应用异常退出后的进程清理
class ProcessRegistry {
  static final Logger _logger = AppLogger.processRegistry;
  static ProcessRegistry? _instance;
  static ProcessRegistry get instance => _instance ??= ProcessRegistry._();

  ProcessRegistry._();

  /// 当前应用实例的唯一标识
  late final String _appInstanceId = _generateInstanceId();
  
  /// 进程记录缓存
  final Map<int, ProcessRecord> _records = {};

  /// 是否已初始化
  bool _initialized = false;

  /// 获取应用实例 ID
  String get appInstanceId => _appInstanceId;

  /// 生成唯一实例 ID
  String _generateInstanceId() {
    return '${DateTime.now().millisecondsSinceEpoch}_${pid}';
  }

  /// 初始化注册表
  ///
  /// 从 [HiveStorage.processRegistryBox] 加载记录。0.4.0 之前的版本会在
  /// MigrationRunner 阶段把旧的 `~/.agentos/process_registry.json` 自动写入此 Box。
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

  /// 保存记录到 Hive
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

  /// 注册进程
  /// 
  /// [pid] 进程 ID
  /// [port] 服务端口
  /// [processType] 进程类型
  /// [modelId] 模型 ID（可选）
  /// [modelType] 模型类型（可选）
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

  /// 注销进程
  /// 
  /// [pid] 进程 ID
  Future<void> unregisterProcess(int pid) async {
    await initialize();
    
    if (_records.containsKey(pid)) {
      _records.remove(pid);
      await _saveToFile();
      _logger.info('注销进程: PID=$pid');
    }
  }

  /// 检查进程是否存活
  bool _isProcessAlive(int pid) {
    try {
      if (Platform.isWindows) {
        final result = Process.runSync('tasklist', ['/FI', 'PID eq $pid', '/NH']);
        return result.stdout.toString().contains(pid.toString());
      } else {
        // Unix: 发送信号 0 检查进程是否存在
        final result = Process.runSync('kill', ['-0', pid.toString()]);
        return result.exitCode == 0;
      }
    } catch (e) {
      return false;
    }
  }

  /// 终止进程
  /// 
  /// 先发送 SIGTERM，等待后发送 SIGKILL
  Future<bool> _killProcess(int pid, {Duration gracePeriod = const Duration(seconds: 3)}) async {
    try {
      if (Platform.isWindows) {
        final result = await Process.run('taskkill', ['/F', '/PID', pid.toString()]);
        return result.exitCode == 0;
      } else {
        // 先发送 SIGTERM
        Process.killPid(pid, ProcessSignal.sigterm);
        
        // 等待进程退出
        final endTime = DateTime.now().add(gracePeriod);
        while (DateTime.now().isBefore(endTime)) {
          await Future.delayed(const Duration(milliseconds: 100));
          if (!_isProcessAlive(pid)) {
            return true;
          }
        }
        
        // 如果还在运行，发送 SIGKILL
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (e) {
          // 进程可能已经退出
        }
        
        return !_isProcessAlive(pid);
      }
    } catch (e) {
      _logger.severe('终止进程失败 (PID=$pid): $e');
      return false;
    }
  }

  /// 清理孤儿进程
  /// 
  /// 检查注册表中的进程，终止仍在运行的残留进程
  /// 返回: 清理的进程数
  Future<int> cleanupOrphanedProcesses() async {
    await initialize();
    
    int cleanedCount = 0;
    final pidsToRemove = <int>[];
    
    for (final record in _records.values.toList()) {
      // 跳过当前应用实例的进程（它们是正常运行的）
      if (record.appInstanceId == _appInstanceId) {
        continue;
      }
      
      // 检查进程是否仍在运行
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
      
      // 无论是否成功终止，都从记录中移除（进程可能已经退出）
      pidsToRemove.add(record.pid);
    }
    
    // 移除已处理的记录
    for (final pid in pidsToRemove) {
      _records.remove(pid);
    }
    
    if (pidsToRemove.isNotEmpty) {
      await _saveToFile();
    }
    
    return cleanedCount;
  }

  /// 按进程名扫描并清理残留进程（兜底机制）
  /// 
  /// 扫描所有 llama-server 和 whisper-server 进程
  /// 对于占用本应用端口范围的进程进行终止
  Future<int> scanAndCleanupByProcessName() async {
    int cleanedCount = 0;
    
    // try {
    //   if (Platform.isMacOS || Platform.isLinux) {
    //     // 查找所有 llama-server 进程
    //     cleanedCount += await _cleanupProcessesByName('llama-server');
    //     cleanedCount += await _cleanupProcessesByName('llama_server');
        
    //     // 查找所有 whisper-server 进程
    //     cleanedCount += await _cleanupProcessesByName('whisper-server');
    //     cleanedCount += await _cleanupProcessesByName('whisper_server');
    //   } else if (Platform.isWindows) {
    //     cleanedCount += await _cleanupWindowsProcessesByName('llama-server.exe');
    //     cleanedCount += await _cleanupWindowsProcessesByName('whisper-server.exe');
    //   }
    // } catch (e) {
    //   print('[ProcessRegistry] 进程扫描失败: $e');
    // }
    
    return cleanedCount;
  }

  /// Unix: 按进程名清理
  Future<int> _cleanupProcessesByName(String processName) async {
    int cleanedCount = 0;
    
    try {
      // 使用 pgrep 查找进程
      final result = await Process.run('pgrep', ['-f', processName]);
      if (result.exitCode == 0) {
        final pids = result.stdout.toString().trim().split('\n')
            .where((s) => s.isNotEmpty)
            .map((s) => int.tryParse(s))
            .whereType<int>()
            .toList();
        
        for (final pid in pids) {
          // 排除当前应用实例管理的进程
          if (_records.containsKey(pid) && _records[pid]!.appInstanceId == _appInstanceId) {
            continue;
          }
          
          // 检查进程是否在本应用的端口范围内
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

  /// Windows: 按进程名清理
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
              // 排除当前应用实例管理的进程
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

  /// 检查进程是否监听已注册的端口或首选端口
  Future<bool> _isProcessInOurPortRange(int pid) async {
    try {
      if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('lsof', ['-i', '-P', '-n', '-p', pid.toString()]);
        if (result.exitCode == 0) {
          final output = result.stdout.toString();

          // 收集需要检查的端口：已注册端口 + 首选端口
          final portsToCheck = <int>{
            for (final r in _records.values) r.port,
            for (final t in ModelTask.values) t.preferredPort,
          };
          for (final port in portsToCheck) {
            if (output.contains(':$port')) {
              return true;
            }
          }
        }
      }
    } catch (e) {
      // 如果检测失败，保守处理，假设是我们的进程
      return true;
    }
    
    return false;
  }

  /// 清理当前实例注册的所有进程
  /// 
  /// 用于应用正常退出时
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

  /// 获取当前实例的所有进程记录
  List<ProcessRecord> getCurrentInstanceRecords() {
    return _records.values
        .where((r) => r.appInstanceId == _appInstanceId)
        .toList();
  }

  /// 清空注册表
  Future<void> clear() async {
    _records.clear();
    await _saveToFile();
  }

  void dispose() {
    _records.clear();
  }
}
