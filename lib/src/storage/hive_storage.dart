import 'package:hive/hive.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../logging/app_logger.dart';
import '../model/model_repository.dart';
import 'model_records.dart';

/// 应用持久化数据的 Hive 存储入口
///
/// 模型相关 Box（参考 `migration_0_4_0.dart` 中的迁移逻辑）：
///   * [boxImportedModels]      已导入本地模型的元数据
///   * [boxModelContextSizes]   每个模型的 ctx-size 配置
///   * [boxCustomRemoteModels]  用户自定义远端模型
///   * [boxRemoteModelsCache]   平台远端模型缓存
///
/// 应用偏好 / 状态 Box（同样在 0.4.0 由 JSON 迁移至 Hive）：
///   * [boxModelManagerSettings] 模型管理器设置（自动运行/上次运行/缓存目录等）
///   * [boxProcessRegistry]      llama/whisper/tts 子进程注册表（JSON 字符串）
///   * [boxOpentoolBuiltinState] 内置 opentool server 同步状态
///   * [boxOpentoolServerNames]  serverId → 显示名缓存
///   * [boxDockConfig]           Dock 系统/外部应用顺序与隐藏列表
///   * [boxSystemPrefs]          系统偏好（主题、壁纸、语言等）
///   * [boxUpdateServerConfig]   自动更新服务器自定义配置
///
/// `download_states` 维持原 JSON 文件，因为它依赖磁盘 `.download` 临时文件，
/// 与 Hive 抽象耦合度低，迁移收益小。
///
/// 所有 Box 文件存放在 `<appSupportDir>/hive_storage/` 子目录下，避免污染主目录。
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

  /// 计算 Hive 数据目录（与 [Hive.init] 使用的目录一致）
  ///
  /// 在迁移阶段会被复用以校验 Hive 是否已就绪。
  static String hiveDirFor(String appSupportPath) =>
      path.join(appSupportPath, _hiveSubDir);

  /// 初始化 Hive 与所有业务 Box；幂等。
  ///
  /// 由 [MigrationRunner] 在换根导入之后、首个依赖 Hive 的迁移之前调用。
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

  /// 关闭所有 Box（应用退出时可调用；不强制）
  static Future<void> close() async {
    if (!_initialized) return;
    await Hive.close();
    _initialized = false;
    _hiveDir = null;
  }

  // ===== 强类型 Box 访问器 =====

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

  /// 调试/诊断用：当前 Hive 数据目录（未初始化返回 null）
  static String? get hiveDir => _hiveDir;
}
