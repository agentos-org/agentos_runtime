/// AgentOS Runtime platform host abstraction
///
/// The runtime accesses host capabilities through this interface.
/// `agentos_desktop` provides `FlutterRuntimeHost`.
/// `agentos` provides `AgentOSRuntimeHost`.
library;

import 'runtime_events.dart';

/// Run profile
enum RuntimeProfile {
  /// Desktop: all services
  desktop,

  /// Embedded: resource constrained, non-core services start on demand
  embedded,
}

/// Platform host interface
abstract class RuntimeHost {
  /// Data root directory.
  /// `agentos_desktop` uses its application support directory.
  /// `agentos` reads the directory from configuration.
  String get dataDir;

  /// List of root directories to look up external service binaries (in priority order, may be empty)
  ///
  /// Each managed service checks these directories before its own default lookup paths.
  List<String> get binSearchPaths;

  /// Log directory of service child processes (null means use dataDir/logs)
  String? serviceLogDir(String serviceName);

  /// Read a built-in asset (such as the built-in model manifest JSON)
  ///
  /// [key] is the relative asset path, such as `assets/data/models/builtin_models.json`.
  /// `agentos_desktop` uses `rootBundle`. `agentos` reads from its configured asset directory.
  Future<String> loadAsset(String key);

  /// Host notification callback.
  /// `agentos_desktop` uses `NotificationService`. `agentos` uses NotifyKit and logs.
  void notify(RuntimeNotification notification);

  /// Run profile
  RuntimeProfile get profile;
}

/// Global environment access point used inside the runtime
///
/// Bound early at startup by [AgentOSRuntime.create] / [RuntimeEnv.bind],
/// so service code migrated from the desktop can obtain host capabilities such as
/// the data directory, assets and notifications without depending on Flutter.
class RuntimeEnv {
  RuntimeEnv._();

  static RuntimeHost? _host;
  static List<String> _legacyDataDirs = const [];

  /// Bind the host (idempotent: when bound repeatedly the last one wins)
  ///
  /// [legacyDataDirs] is used by the 0.5.3 root-switch migration; normally injected by [AgentOSRuntime.create]
  /// from [RuntimeConfig], and host implementations do not need to be aware of it.
  static void bind(
    RuntimeHost host, {
    List<String> legacyDataDirs = const [],
  }) {
    _host = host;
    _legacyDataDirs = List.of(legacyDataDirs);
  }

  static bool get isBound => _host != null;

  static RuntimeHost get host {
    final h = _host;
    if (h == null) {
      throw StateError(
        'RuntimeEnv 未绑定宿主，请先调用 AgentOSRuntime.create() 或 RuntimeEnv.bind()。',
      );
    }
    return h;
  }

  /// Candidate legacy data roots (for the root-switch migration; empty when not bound)
  static List<String> get legacyDataDirs => List.unmodifiable(_legacyDataDirs);

  /// Data root directory
  static String get dataDir => host.dataDir;

  /// Binary lookup directories
  static List<String> get binSearchPaths => host.binSearchPaths;

  /// Service log directory
  static String? serviceLogDir(String serviceName) =>
      host.serviceLogDir(serviceName);

  /// Read a built-in asset
  static Future<String> loadAsset(String key) => host.loadAsset(key);

  /// Send a host notification
  static void notify(RuntimeNotification notification) =>
      host.notify(notification);

  /// Run profile (treated as desktop when not bound)
  static RuntimeProfile get profile =>
      _host?.profile ?? RuntimeProfile.desktop;
}
