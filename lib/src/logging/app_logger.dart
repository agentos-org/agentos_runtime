import 'package:logging/logging.dart';

/// Log module groups
enum LogModuleGroup { core, aiModel, backendService, app, system }

/// Log module information
class LogModuleInfo {
  final String name;
  final LogModuleGroup group;

  const LogModuleInfo({required this.name, required this.group});
}

/// Application logger factory class
///
/// Provides a unified Logger access interface
class AppLogger {
  /// Cached Logger instances
  static final Map<String, Logger> _loggers = {};

  /// Get the Logger of the given module
  ///
  /// [name] module name; a class name or functional module name is recommended
  ///
  /// Example:
  /// ```dart
  /// final _logger = AppLogger.getLogger('Bootstrap');
  /// _logger.info('System starting...');
  /// ```
  static Logger getLogger(String name) {
    return _loggers.putIfAbsent(name, () => Logger(name));
  }

  /// Predefined module Loggers
  ///
  /// Convenient access to common modules

  // Core modules
  static Logger get bootstrap => getLogger('Bootstrap');
  static Logger get migration => getLogger('Migration');
  static Logger get daemonManager => getLogger('DaemonManager');
  static Logger get gateway => getLogger('Gateway');

  // LLM related
  static Logger get llamaService => getLogger('LlamaService');
  static Logger get whisperService => getLogger('WhisperService');
  static Logger get ttsService => getLogger('TtsService');
  static Logger get processRegistry => getLogger('ProcessRegistry');
  static Logger get modelRepository => getLogger('ModelRepository');
  static Logger get modelManager => getLogger('ModelManager');

  // Service module - main Logger (service management logic: start/stop, health checks, etc.)
  static Logger get embeddingService => getLogger('EmbeddingService');
  static Logger get agentServer => getLogger('AgentServer');
  static Logger get opentoolDaemon => getLogger('OpentoolDaemon');
  static Logger get harnessServer => getLogger('HarnessServer');

  // System services
  static Logger get trayService => getLogger('TrayService');
  static Logger get installedAppService => getLogger('InstalledAppService');
  static Logger get bundledAppService => getLogger('BundledAppService');
  static Logger get processMonitor => getLogger('ProcessMonitor');

  // App module
  static Logger get appStore => getLogger('AppStore');
  static Logger get terminal => getLogger('Terminal');
  static Logger get chatController => getLogger('ChatController');
  static Logger get liteagentController => getLogger('LiteagentController');
  static Logger get settings => getLogger('Settings');

  // Desktop module
  static Logger get systemProvider => getLogger('SystemProvider');

  /// Metadata list of all registered modules (arranged by group)
  static const List<LogModuleInfo> allModules = [
    // Core modules
    LogModuleInfo(name: 'Bootstrap', group: LogModuleGroup.core),
    LogModuleInfo(name: 'BootController', group: LogModuleGroup.core),
    LogModuleInfo(name: 'Migration', group: LogModuleGroup.core),
    LogModuleInfo(name: 'DaemonManager', group: LogModuleGroup.core),
    LogModuleInfo(name: 'Gateway', group: LogModuleGroup.core),

    // AI/model services
    LogModuleInfo(name: 'LlamaService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'WhisperService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'TtsService', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ProcessRegistry', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ModelRepository', group: LogModuleGroup.aiModel),
    LogModuleInfo(name: 'ModelManager', group: LogModuleGroup.aiModel),

    // Backend services
    LogModuleInfo(
      name: 'EmbeddingService',
      group: LogModuleGroup.backendService,
    ),
    LogModuleInfo(name: 'AgentServer', group: LogModuleGroup.backendService),
    LogModuleInfo(name: 'OpentoolDaemon', group: LogModuleGroup.backendService),
    LogModuleInfo(name: 'HarnessServer', group: LogModuleGroup.backendService),

    // Apps/UI
    LogModuleInfo(name: 'AppStore', group: LogModuleGroup.app),
    LogModuleInfo(name: 'Terminal', group: LogModuleGroup.app),
    LogModuleInfo(name: 'ChatController', group: LogModuleGroup.app),
    LogModuleInfo(name: 'LiteagentController', group: LogModuleGroup.app),
    LogModuleInfo(name: 'Settings', group: LogModuleGroup.app),
    LogModuleInfo(name: 'SystemProvider', group: LogModuleGroup.app),

    // System services
    LogModuleInfo(name: 'TrayService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'InstalledAppService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'BundledAppService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'ProcessMonitor', group: LogModuleGroup.system),
    LogModuleInfo(name: 'AppUpdateService', group: LogModuleGroup.system),
    LogModuleInfo(name: 'SparkleNativeBridge', group: LogModuleGroup.system),
    LogModuleInfo(name: 'UpdateConfigService', group: LogModuleGroup.system),
  ];

  /// Get the list of all module names
  static List<String> get allModuleNames =>
      allModules.map((m) => m.name).toList();

  /// Get the module list by group
  static Map<LogModuleGroup, List<LogModuleInfo>> get modulesByGroup {
    final map = <LogModuleGroup, List<LogModuleInfo>>{};
    for (final module in allModules) {
      map.putIfAbsent(module.group, () => []).add(module);
    }
    return map;
  }
}
