import 'package:hive/hive.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../logging/app_logger.dart';
import '../model/model_repository.dart';
import 'model_records.dart';

/// Hive storage entry point for app persistent data
///
/// Model-related Boxes (see the migration logic in `migration_0_4_0.dart`):
///   * [boxImportedModels]      metadata of imported local models
///   * [boxModelContextSizes]   ctx-size configuration of each model
///   * [boxCustomRemoteModels]  user-defined remote models
///   * [boxRemoteModelsCache]   platform remote model cache
///
/// App preference / state Boxes (also migrated from JSON to Hive in 0.4.0):
///   * [boxModelManagerSettings] model manager settings (auto-run / last run / cache directory, etc.)
///   * [boxProcessRegistry]      llama/whisper/tts subprocess registry (JSON string)
///   * [boxOpentoolBuiltinState] sync state of built-in opentool servers
///   * [boxOpentoolServerNames]  serverId -> display name cache
///   * [boxDockConfig]           Dock order of system/external apps and the hidden list
///   * [boxSystemPrefs]          system preferences (theme, wallpaper, language, etc.)
///   * [boxUpdateServerConfig]   custom configuration of the auto-update server
///
/// `download_states` stays as the original JSON file, because it depends on the on-disk `.download` temporary files,
/// has a low degree of coupling with the Hive abstraction, and migrating it brings little benefit.
///
/// All Box files are stored under the `<appSupportDir>/hive_storage/` subdirectory, to avoid polluting the main directory.
class HiveStorage {
  static final Logger _logger = AppLogger.bootstrap;

  static const String _hiveSubDir = 'hive_storage';

  static const String boxImportedModels = 'agentos.imported_models';
  static const String boxModelContextSizes = 'agentos.model_context_sizes';
  static const String boxCustomRemoteModels = 'agentos.custom_remote_models';
  static const String boxRemoteModelsCache = 'agentos.remote_models_cache';
  static const String boxAppModels = 'agentos.app_models';

  static const String boxModelManagerSettings =
      'agentos.model_manager_settings';
  static const String boxProcessRegistry = 'agentos.process_registry';
  static const String boxOpentoolBuiltinState =
      'agentos.opentool_builtin_state';
  static const String boxOpentoolServerNames =
      'agentos.opentool_server_names';
  static const String boxDockConfig = 'agentos.dock_config';
  static const String boxSystemPrefs = 'agentos.system_prefs';
  static const String boxUpdateServerConfig = 'agentos.update_server_config';
  static const String boxTransferHistory = 'agentos.transfer_history';

  static bool _initialized = false;
  static String? _hiveDir;

  static bool get isInitialized => _initialized;

  /// Compute the Hive data directory (consistent with the directory used by [Hive.init])
  ///
  /// Reused in the migration phase to verify that Hive is ready.
  static String hiveDirFor(String appSupportPath) =>
      path.join(appSupportPath, _hiveSubDir);

  /// Initialize Hive and all business Boxes; idempotent.
  ///
  /// Called by [MigrationRunner] after the root-switch import and before the first Hive-dependent migration.
  static Future<void> init(String appSupportPath) async {
    if (_initialized) return;

    final dir = hiveDirFor(appSupportPath);
    Hive.init(dir);
    _hiveDir = dir;

    _registerAdapters();

    await Future.wait([
      Hive.openBox<ImportedModelRecord>(boxImportedModels),
      Hive.openBox<int>(boxModelContextSizes),
      Hive.openBox<RemoteModelRecord>(boxCustomRemoteModels),
      Hive.openBox<RemoteModelRecord>(boxRemoteModelsCache),
      Hive.openBox<AppModelRecord>(boxAppModels),
      Hive.openBox<dynamic>(boxModelManagerSettings),
      Hive.openBox<String>(boxProcessRegistry),
      Hive.openBox<dynamic>(boxOpentoolBuiltinState),
      Hive.openBox<String>(boxOpentoolServerNames),
      Hive.openBox<dynamic>(boxDockConfig),
      Hive.openBox<dynamic>(boxSystemPrefs),
      Hive.openBox<dynamic>(boxUpdateServerConfig),
      Hive.openBox<String>(boxTransferHistory),
    ]);

    _initialized = true;
    _logger.info('Hive 初始化完成: $dir');
  }

  static void _registerAdapters() {
    void reg<T>(TypeAdapter<T> adapter) {
      if (!Hive.isAdapterRegistered(adapter.typeId)) {
        Hive.registerAdapter<T>(adapter);
      }
    }

    reg<ModelTask>(ModelTaskAdapter());
    reg<Modality>(ModalityAdapter());
    reg<ModelCapabilities>(ModelCapabilitiesAdapter());
    reg<ImportedModelRecord>(ImportedModelRecordAdapter());
    reg<RemoteModelRecord>(RemoteModelRecordAdapter());
    reg<AppModelRecord>(AppModelRecordAdapter());
  }

  /// Close all Boxes (can be called on app exit; not mandatory)
  static Future<void> close() async {
    if (!_initialized) return;
    await Hive.close();
    _initialized = false;
    _hiveDir = null;
  }

  // ===== Strongly typed Box accessors =====

  static Box<ImportedModelRecord> get importedModelsBox {
    _ensureInitialized();
    return Hive.box<ImportedModelRecord>(boxImportedModels);
  }

  static Box<int> get modelContextSizesBox {
    _ensureInitialized();
    return Hive.box<int>(boxModelContextSizes);
  }

  static Box<RemoteModelRecord> get customRemoteModelsBox {
    _ensureInitialized();
    return Hive.box<RemoteModelRecord>(boxCustomRemoteModels);
  }

  static Box<RemoteModelRecord> get remoteModelsCacheBox {
    _ensureInitialized();
    return Hive.box<RemoteModelRecord>(boxRemoteModelsCache);
  }

  static Box<AppModelRecord> get appModelsBox {
    _ensureInitialized();
    return Hive.box<AppModelRecord>(boxAppModels);
  }

  static Box<dynamic> get modelManagerSettingsBox {
    _ensureInitialized();
    return Hive.box<dynamic>(boxModelManagerSettings);
  }

  static Box<String> get processRegistryBox {
    _ensureInitialized();
    return Hive.box<String>(boxProcessRegistry);
  }

  static Box<dynamic> get opentoolBuiltinStateBox {
    _ensureInitialized();
    return Hive.box<dynamic>(boxOpentoolBuiltinState);
  }

  static Box<String> get opentoolServerNamesBox {
    _ensureInitialized();
    return Hive.box<String>(boxOpentoolServerNames);
  }

  static Box<dynamic> get dockConfigBox {
    _ensureInitialized();
    return Hive.box<dynamic>(boxDockConfig);
  }

  static Box<dynamic> get systemPrefsBox {
    _ensureInitialized();
    return Hive.box<dynamic>(boxSystemPrefs);
  }

  static Box<dynamic> get updateServerConfigBox {
    _ensureInitialized();
    return Hive.box<dynamic>(boxUpdateServerConfig);
  }

  static Box<String> get transferHistoryBox {
    _ensureInitialized();
    return Hive.box<String>(boxTransferHistory);
  }

  static void _ensureInitialized() {
    if (!_initialized) {
      throw StateError(
        'HiveStorage 未初始化，请在 Bootstrap 入口调用 HiveStorage.init() 之后再访问。',
      );
    }
  }

  /// For debugging/diagnostics: the current Hive data directory (null if not initialized)
  static String? get hiveDir => _hiveDir;
}
