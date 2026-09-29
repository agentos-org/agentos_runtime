import 'config/api_config.dart';

/// AgentOS Runtime 配置
class RuntimeConfig {
  /// Gateway 端口
  final int gatewayPort;

  /// Gateway 是否对局域网开放（false 时仅监听 127.0.0.1）
  final bool gatewayExposeLan;

  /// 是否启动 embeddings 服务（null 时按运行档位决定：desktop 启动，embedded 不启动）
  final bool? startEmbeddings;

  /// 是否启动 Harness sidecar。
  ///
  /// 默认关闭，避免改变其它 runtime 宿主的进程集合；当前 AgentOS
  /// 入口会显式打开它，因为 Harness WebApp 由该应用内置。
  final bool startHarness;

  /// Harness sidecar 监听端口
  final int harnessPort;

  /// Harness sidecar 使用的 Node.js 路径（供 DeepSeek 引擎使用）
  final String? harnessNodeBin;

  /// AgentOS Admin API loopback URL, made available only to the Harness
  /// process for trusted system-to-App OpenTool broker calls.
  final String? harnessAdminApiUrl;

  /// 是否在启动时执行数据迁移
  final bool runMigrations;

  /// 是否在启动时清理孤儿进程
  final bool cleanupOrphanedProcesses;

  /// 是否在启动后执行模型自动运行
  final bool autoRunModels;

  /// 旧版数据根候选（用于 0.5.3 换根导入；embedding 保持默认空列表）
  ///
  /// desktop 通常传入 `path_provider` 按 Bundle ID / VersionInfo 解析出的旧 Support。
  final List<String> legacyDataDirs;

  const RuntimeConfig({
    this.gatewayPort = ApiConfig.defaultPort,
    this.gatewayExposeLan = true,
    this.startEmbeddings,
    this.startHarness = false,
    this.harnessPort = ApiConfig.defaultHarnessPort,
    this.harnessNodeBin,
    this.harnessAdminApiUrl,
    this.runMigrations = true,
    this.cleanupOrphanedProcesses = true,
    this.autoRunModels = false,
    this.legacyDataDirs = const [],
  });
}
