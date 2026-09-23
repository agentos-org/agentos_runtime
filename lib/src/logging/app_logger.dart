import 'package:logging/logging.dart';

/// 日志模块分组
enum LogModuleGroup { core, aiModel, backendService, app, system }

/// 日志模块信息
class LogModuleInfo {
  final String name;
  final LogModuleGroup group;

  const LogModuleInfo({required this.name, required this.group});
}

/// 应用日志工厂类
///
/// 提供统一的 Logger 获取接口
class AppLogger {
  /// 缓存的 Logger 实例
  static final Map<String, Logger> _loggers = {};

  /// 获取指定模块的 Logger
  ///
  /// [name] 模块名称，建议使用类名或功能模块名
  ///
  /// 示例:
  /// ```dart
  /// final _logger = AppLogger.getLogger('Bootstrap');
  /// _logger.info('系统启动中...');
  /// ```
  static Logger getLogger(String name) {
    return _loggers.putIfAbsent(name, () => Logger(name));
  }

  /// 预定义的模块 Logger
  ///
  /// 提供常用模块的便捷访问

  // 核心模块
  static Logger get bootstrap => getLogger('Bootstrap');
  static Logger get migration => getLogger('Migration');
  static Logger get daemonManager => getLogger('DaemonManager');
  static Logger get gateway => getLogger('Gateway');

  // LLM 相关
  static Logger get llamaService => getLogger('LlamaService');
  static Logger get whisperService => getLogger('WhisperService');
  static Logger get ttsService => getLogger('TtsService');
  static Logger get processRegistry => getLogger('ProcessRegistry');
  static Logger get modelRepository => getLogger('ModelRepository');
  static Logger get modelManager => getLogger('ModelManager');

  // 服务模块 - 主 Logger（服务管理逻辑：启停、健康检查等）
  static Logger get embeddingService => getLogger('EmbeddingService');
  static Logger get agentServer => getLogger('AgentServer');
  static Logger get opentoolDaemon => getLogger('OpentoolDaemon');
  static Logger get harnessServer => getLogger('HarnessServer');

  // 系统服务
  static Logger get trayService => getLogger('TrayService');
  static Logger get installedAppService => getLogger('InstalledAppService');
  static Logger get bundledAppService => getLogger('BundledAppService');
  static Logger get processMonitor => getLogger('ProcessMonitor');

  // 应用模块
  static Logger get appStore => getLogger('AppStore');
  static Logger get terminal => getLogger('Terminal');
  static Logger get chatController => getLogger('ChatController');
  static Logger get liteagentController => getLogger('LiteagentController');
  static Logger get settings => getLogger('Settings');

  // 桌面模块
  static Logger get systemProvider => getLogger('SystemProvider');

  /// 所有已注册模块的元数据列表（按分组排列）
  static const List<LogModuleInfo> allModules = [
    // 核心模块
    LogModuleInfo(name: 'Bootstrap', group: LogModuleGroup.core),
    LogModuleInfo(name: 'BootController', group: LogModuleGroup.core),
    LogModuleInfo(name: 'Migration', group: LogModuleGroup.core),
    LogModuleInfo(name: 'DaemonManager', group: LogModuleGroup.core),
    LogModuleInfo(name: 'Gateway', group: LogModuleGroup.core),

    // AI/模型服务
    LogModuleInfo(name: 'LlamaService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'WhisperService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'TtsService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ProcessRegistry', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ModelRepository', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ModelManager', group: LogModuleGroup.aiModel),

    // 后端服务
    LogModuleInfo(
      name: 'EmbeddingService',
      group: LogModuleGroup.backendService,
    ),
    LogModuleInfo(name: 'AgentServer', group: LogModuleGroup.backendService),
    LogModuleInfo(name: 'OpentoolDaemon', group: LogModuleGroup.backendService),
    LogModuleInfo(name: 'HarnessServer', group: LogModuleGroup.backendService),

    // 应用/UI
    LogModuleInfo(name: 'AppStore', group: LogModuleGroup.app),
    LogModuleInfo(name: 'Terminal', group: LogModuleGroup.app),
    LogModuleInfo(name: 'ChatController', group: LogModuleGroup.app),
    LogModuleInfo(name: 'LiteagentController', group: LogModuleGroup.app),
    LogModuleInfo(name: 'Settings', group: LogModuleGroup.app),
    LogModuleInfo(name: 'SystemProvider', group: LogModuleGroup.app),

    // 系统服务
    LogModuleInfo(name: 'TrayService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'InstalledAppService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'BundledAppService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'ProcessMonitor', group: LogModuleGroup.system),
    LogModuleInfo(name: 'AppUpdateService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'SparkleNativeBridge', group: LogModuleGroup.system),
    LogModuleInfo(name: 'UpdateConfigService', group: LogModuleGroup.system),
  ];

  /// 获取所有模块名称列表
  static List<String> get allModuleNames =>
      allModules.map((m) => m.name).toList();

  /// 按分组获取模块列表
  static Map<LogModuleGroup, List<LogModuleInfo>> get modulesByGroup {
    final map = <LogModuleGroup, List<LogModuleInfo>>{};
    for (final module in allModules) {
      map.putIfAbsent(module.group, () => []).add(module);
    }
    return map;
  }
}
