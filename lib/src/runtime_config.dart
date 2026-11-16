import 'config/api_config.dart';

/// AgentOS Runtime configuration
class RuntimeConfig {
  /// Gateway port
  final int gatewayPort;

  /// Whether the Gateway is open to the LAN (when false it only listens on 127.0.0.1)
  final bool gatewayExposeLan;

  /// Whether to start the embeddings service (when null it is decided by the run profile: desktop starts it, embedded does not)
  final bool? startEmbeddings;

  /// Whether to start the host-managed HarnessKit service.
  ///
  /// Started with AgentOS Runtime by default; the App itself does not need to start the Harness HTTP service.
  /// Special embedding hosts can turn it off explicitly.
  final bool startHarness;

  /// Harness sidecar listening port
  final int harnessPort;

  /// Node.js path used by the Harness sidecar (for the DeepSeek engine)
  final String? harnessNodeBin;

  /// AgentOS Admin API URL passed to the Harness when configured.
  final String? harnessAdminApiUrl;

  /// AppKit bundle IDs allowed to use host-provided App OpenTool functions.
  /// Bundle IDs are currently self-declared by AppKit clients.
  final Set<String> appToolConsumerBundleIds;

  /// Whether to run data migration at startup
  final bool runMigrations;

  /// Whether to clean up orphan processes at startup
  final bool cleanupOrphanedProcesses;

  /// Whether to run model auto-run after startup
  final bool autoRunModels;

  /// Candidates of old data roots (used for the 0.5.3 root-switch import; embedding keeps the default empty list)
  ///
  /// desktop usually passes the old Support resolved by `path_provider` from the Bundle ID / VersionInfo.
  final List<String> legacyDataDirs;

  const RuntimeConfig({
    this.gatewayPort = ApiConfig.defaultPort,
    this.gatewayExposeLan = true,
    this.startEmbeddings,
    this.startHarness = true,
    this.harnessPort = ApiConfig.defaultHarnessPort,
    this.harnessNodeBin,
    this.harnessAdminApiUrl,
    this.appToolConsumerBundleIds = const {},
    this.runMigrations = true,
    this.cleanupOrphanedProcesses = true,
    this.autoRunModels = false,
    this.legacyDataDirs = const [],
  });
}
