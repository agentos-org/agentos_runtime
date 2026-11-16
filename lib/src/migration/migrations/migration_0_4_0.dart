import 'dart:convert';
import 'dart:io';

import 'package:hive/hive.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../model/model_repository.dart';
import '../../storage/hive_storage.dart';
import '../../storage/model_records.dart';
import '../../logging/app_logger.dart';
import '../migration.dart';

/// 0.4.0: full migration of app persistence data from JSON to Hive + ModelTask/ModelCapabilities schema upgrade
///
/// Legacy JSON files involved:
///
/// Model related:
///   1. `<modelsDir>/.imported_models.json`             → boxImportedModels
///   2. `<modelsDir>/.models_context_size.json`         → boxModelContextSizes
///   3. `~/.agentos/custom_remote_models.json`          → boxCustomRemoteModels
///   4. `~/.agentos/remote_models_cache.json`           → boxRemoteModelsCache
///
/// App preferences / state:
///   5. `~/.agentos/model_manager_settings.json`        → boxModelManagerSettings
///   6. `~/.agentos/process_registry.json`              → boxProcessRegistry
///   7. `~/.agentos/opentool_builtin_state.json`        → boxOpentoolBuiltinState
///   8. `~/.agentos/opentool_server_names.json`         → boxOpentoolServerNames
///   9. `<appSupportDir>/dock_config.json`              → boxDockConfig
///   10. `<appSupportDir>/system_prefs.json`            → boxSystemPrefs
///   11. `<appSupportDir>/update_server_config.json`    → boxUpdateServerConfig
///
/// The migration also performs the schema upgrade:
///   * legacy field `type` -> new field `task` (including mappings such as imageTextToText / textGeneration / audioTextToText)
///   * legacy field `capabilities.vision: true` -> new expression: inject [Modality.image] into inputModalities
///
/// Since the custom model cache directory setting is stored in `~/.agentos/model_manager_settings.json`,
/// and this setting has not been loaded by ModelManagerController during the Bootstrap phase, the migration reads this
/// file proactively to scan "the modelsDir the user actually uses" correctly.
class Migration040 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.4.0';

  @override
  String get description => '应用持久化数据 JSON → Hive；ModelTask/Modality schema 升级';

  @override
  Future<void> migrate(String appSupportPath) async {
    if (!HiveStorage.isInitialized) {
      throw StateError('Migration040: HiveStorage 未初始化');
    }

    // Scan both the default directory and (if configured) the custom cache directory
    final modelsDirs = await _resolveModelsDirs(appSupportPath);

    final movedFiles = <File>[];

    for (final modelsDir in modelsDirs) {
      final importedFile = File(path.join(modelsDir, '.imported_models.json'));
      if (await importedFile.exists()) {
        await _migrateImportedModels(importedFile);
        movedFiles.add(importedFile);
      }

      final ctxFile = File(path.join(modelsDir, '.models_context_size.json'));
      if (await ctxFile.exists()) {
        await _migrateContextSizes(ctxFile);
        movedFiles.add(ctxFile);
      }
    }

    final agentosDir = _agentosDirInHome();
    if (agentosDir != null) {
      final customFile = File(path.join(agentosDir, 'custom_remote_models.json'));
      if (await customFile.exists()) {
        await _migrateRemoteList(
          file: customFile,
          box: HiveStorage.customRemoteModelsBox,
        );
        movedFiles.add(customFile);
      }

      final cacheFile = File(path.join(agentosDir, 'remote_models_cache.json'));
      if (await cacheFile.exists()) {
        await _migrateRemoteList(
          file: cacheFile,
          box: HiveStorage.remoteModelsCacheBox,
        );
        movedFiles.add(cacheFile);
      }

      // App preference / state configuration (under ~/.agentos)
      final mmSettingsFile =
          File(path.join(agentosDir, 'model_manager_settings.json'));
      if (await mmSettingsFile.exists()) {
        await _migrateModelManagerSettings(mmSettingsFile);
        movedFiles.add(mmSettingsFile);
      }

      final processRegistryFile =
          File(path.join(agentosDir, 'process_registry.json'));
      if (await processRegistryFile.exists()) {
        await _migrateProcessRegistry(processRegistryFile);
        movedFiles.add(processRegistryFile);
      }

      final builtinStateFile =
          File(path.join(agentosDir, 'opentool_builtin_state.json'));
      if (await builtinStateFile.exists()) {
        await _migrateOpentoolBuiltinState(builtinStateFile);
        movedFiles.add(builtinStateFile);
      }

      final serverNamesFile =
          File(path.join(agentosDir, 'opentool_server_names.json'));
      if (await serverNamesFile.exists()) {
        await _migrateOpentoolServerNames(serverNamesFile);
        movedFiles.add(serverNamesFile);
      }
    }

    // Configuration under <appSupportDir>
    final dockConfigFile = File(path.join(appSupportPath, 'dock_config.json'));
    if (await dockConfigFile.exists()) {
      await _migrateDockConfig(dockConfigFile);
      movedFiles.add(dockConfigFile);
    }

    final systemPrefsFile = File(path.join(appSupportPath, 'system_prefs.json'));
    if (await systemPrefsFile.exists()) {
      await _migrateSystemPrefs(systemPrefsFile);
      movedFiles.add(systemPrefsFile);
    }

    final updateConfigFile =
        File(path.join(appSupportPath, 'update_server_config.json'));
    if (await updateConfigFile.exists()) {
      await _migrateUpdateServerConfig(updateConfigFile);
      movedFiles.add(updateConfigFile);
    }

    // Delete the source files only after everything is written to Hive successfully
    for (final file in movedFiles) {
      try {
        await file.delete();
        _logger.info('已删除旧 JSON: ${file.path}');
      } catch (e) {
        _logger.warning('删除旧 JSON 失败（可忽略）: ${file.path} - $e');
      }
    }
  }

  // ===========================================================================
  // Migration logic of each file
  // ===========================================================================

  Future<void> _migrateImportedModels(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.importedModelsBox;
    final entries = <String, ImportedModelRecord>{};

    raw.forEach((modelId, value) {
      if (value is! Map) return;
      final m = Map<String, dynamic>.from(value);
      final taskStr = (m['task'] ?? m['type']) as String?;
      final task = _coerceTask(taskStr);
      final filePath = m['filePath'] as String?;
      final sizeBytes = m['sizeBytes'];
      final importedAt = m['importedAt'] as String?;

      if (filePath == null || filePath.isEmpty) {
        _logger.warning('跳过空路径的导入模型: $modelId');
        return;
      }

      entries[modelId] = ImportedModelRecord(
        modelId: modelId,
        task: task,
        filePath: filePath,
        sizeBytes: sizeBytes is int
            ? sizeBytes
            : int.tryParse('${sizeBytes ?? 0}') ?? 0,
        importedAt: importedAt,
      );
    });

    await box.putAll(entries);
    _logger.info('已迁移 imported_models: ${entries.length} 条 (来源: ${file.path})');
  }

  Future<void> _migrateContextSizes(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.modelContextSizesBox;
    final entries = <String, int>{};

    raw.forEach((modelId, value) {
      final ctx = value is int ? value : int.tryParse('$value');
      if (ctx == null || ctx <= 0) return;
      entries[modelId] = ctx;
    });

    await box.putAll(entries);
    _logger.info('已迁移 model_context_sizes: ${entries.length} 条 (来源: ${file.path})');
  }

  Future<void> _migrateRemoteList({
    required File file,
    required Box<RemoteModelRecord> box,
  }) async {
    final content = await file.readAsString();
    if (content.isEmpty) return;

    final decoded = jsonDecode(content);
    if (decoded is! List) {
      _logger.warning('跳过非数组结构的远端模型文件: ${file.path}');
      return;
    }

    final records = <String, RemoteModelRecord>{};
    for (final raw in decoded) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final record = _remoteRecordFromLegacyJson(m);
      if (record == null) continue;
      records[record.id] = record;
    }

    await box.putAll(records);
    _logger.info('已迁移 ${file.path}: ${records.length} 条远端模型');
  }

  // ---------------------------------------------------------------------------
  // Migration of app preference / state configuration
  // ---------------------------------------------------------------------------

  Future<void> _migrateModelManagerSettings(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.modelManagerSettingsBox;
    final entries = <String, dynamic>{};

    if (raw['autoRunEnabled'] is bool) {
      entries['autoRunEnabled'] = raw['autoRunEnabled'];
    }
    if (raw['lastRunModelIds'] is List) {
      entries['lastRunModelIds'] =
          (raw['lastRunModelIds'] as List).whereType<String>().toList();
    }
    if (raw['kernelMode'] is String) {
      entries['kernelMode'] = raw['kernelMode'];
    }
    if (raw['customCacheDirEnabled'] is bool) {
      entries['customCacheDirEnabled'] = raw['customCacheDirEnabled'];
    }
    if (raw['customCacheDir'] is String) {
      entries['customCacheDir'] = raw['customCacheDir'];
    }

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 model_manager_settings: ${entries.length} 个字段');
  }

  Future<void> _migrateProcessRegistry(File file) async {
    final content = await file.readAsString();
    if (content.isEmpty) return;

    final dynamic decoded;
    try {
      decoded = jsonDecode(content);
    } catch (e) {
      _logger.warning('process_registry.json 解析失败（已跳过）: $e');
      return;
    }
    if (decoded is! List) {
      _logger.warning('process_registry.json 非数组结构（已跳过）: ${file.path}');
      return;
    }

    final box = HiveStorage.processRegistryBox;
    final entries = <String, String>{};
    for (final raw in decoded) {
      if (raw is! Map) continue;
      final pid = raw['pid'];
      if (pid is! int) continue;
      entries[pid.toString()] = jsonEncode(Map<String, dynamic>.from(raw));
    }

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 process_registry: ${entries.length} 条进程记录');
  }

  Future<void> _migrateOpentoolBuiltinState(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.opentoolBuiltinStateBox;
    final entries = <String, dynamic>{};

    final manifestVersion = raw['manifestVersion'] ?? raw['version'];
    if (manifestVersion is int) {
      entries['__manifestVersion'] = manifestVersion;
    }

    final servers = raw['servers'];
    if (servers is Map) {
      servers.forEach((k, v) {
        if (k is String && v is Map) {
          entries[k] = jsonEncode(Map<String, dynamic>.from(v));
        }
      });
    }

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 opentool_builtin_state: ${entries.length - (entries.containsKey('__manifestVersion') ? 1 : 0)} 个 server 记录');
  }

  Future<void> _migrateOpentoolServerNames(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.opentoolServerNamesBox;
    final entries = <String, String>{};
    raw.forEach((k, v) {
      if (v is String) entries[k] = v;
    });

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 opentool_server_names: ${entries.length} 条');
  }

  Future<void> _migrateDockConfig(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.dockConfigBox;
    final entries = <String, dynamic>{};

    for (final key in const [
      'systemAppOrder',
      'externalAppOrder',
      'hiddenDockApps',
    ]) {
      final value = raw[key];
      if (value is List) {
        entries[key] = value.whereType<String>().toList();
      }
    }

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 dock_config: ${entries.length} 个键');
  }

  Future<void> _migrateSystemPrefs(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.systemPrefsBox;
    final entries = <String, dynamic>{};

    final theme = raw['theme'];
    if (theme is Map && theme['mode'] is String) {
      entries['theme.mode'] = theme['mode'];
    }

    final wallpaper = raw['wallpaper'];
    if (wallpaper is Map) {
      if (wallpaper['type'] is String) {
        entries['wallpaper.type'] = wallpaper['type'];
      }
      if (wallpaper['current'] is String) {
        entries['wallpaper.current'] = wallpaper['current'];
      }
      if (wallpaper['locals'] is List) {
        entries['wallpaper.locals'] =
            (wallpaper['locals'] as List).whereType<String>().toList();
      }
    }

    if (raw['locale'] is String) {
      entries['locale'] = raw['locale'];
    }

    // Remaining top-level boolean keys (compatible with SystemPrefsService.setBool(key, value))
    raw.forEach((k, v) {
      if (k == 'theme' || k == 'wallpaper' || k == 'locale' || k == 'version') {
        return;
      }
      if (v is bool) entries[k] = v;
    });

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 system_prefs: ${entries.length} 个键');
  }

  Future<void> _migrateUpdateServerConfig(File file) async {
    final raw = await _readJsonObject(file);
    if (raw == null) return;

    final box = HiveStorage.updateServerConfigBox;
    final entries = <String, dynamic>{};

    if (raw['useCustomServer'] is bool) {
      entries['useCustomServer'] = raw['useCustomServer'];
    }
    if (raw['customServerAddress'] is String) {
      entries['customServerAddress'] = raw['customServerAddress'];
    }

    if (entries.isNotEmpty) {
      await box.putAll(entries);
    }
    _logger.info('已迁移 update_server_config: ${entries.length} 个键');
  }

  // ===========================================================================
  // Schema upgrade helpers
  // ===========================================================================

  /// Upgrade a single legacy remote model JSON to [RemoteModelRecord]
  ///
  /// - `type` field (legacy) -> `task`
  /// - `capabilities.vision == true` -> inject image into the input modalities
  RemoteModelRecord? _remoteRecordFromLegacyJson(Map<String, dynamic> m) {
    final id = m['id'] as String?;
    if (id == null || id.isEmpty) return null;

    final taskStr = (m['task'] ?? m['type']) as String?;
    final task = _coerceTask(taskStr);

    final inputs = _parseModalities(m['input'] as List<dynamic>?);
    final outputs = _parseModalities(m['output'] as List<dynamic>?);

    final capabilitiesJson = m['capabilities'] as Map<String, dynamic>?;
    final legacyVision = ModelCapabilities.readLegacyVision(capabilitiesJson);
    final mergedInputs = legacyVision && !inputs.contains(Modality.image)
        ? [...inputs, Modality.image]
        : inputs;

    return RemoteModelRecord(
      id: id,
      name: (m['name'] as String?) ?? id,
      alias: (m['alias'] as String?) ?? '',
      description: (m['description'] as String?) ?? '',
      task: task,
      provider: (m['provider'] as String?) ?? 'remote',
      inputModalities: mergedInputs,
      outputModalities: outputs,
      capabilities: ModelCapabilities.fromJson(capabilitiesJson),
      baseUrl: m['baseUrl'] as String?,
      apiKey: m['apiKey'] as String?,
      temperature: (m['temperature'] as num?)?.toDouble(),
      contextSize: m['contextWindowSize'] as int? ?? m['maxTokens'] as int?,
      isDisabled: m['isDisabled'] as bool? ?? false,
    );
  }

  ModelTask _coerceTask(String? raw) {
    if (raw == null) return ModelTask.chat;
    for (final t in ModelTask.values) {
      if (t.name == raw) return t;
    }
    switch (raw) {
      case 'textGeneration':
      case 'imageTextToText':
      case 'completion':
      case 'image_understanding':
      case 'image_generation':
      case 'video_generation':
        return ModelTask.chat;
      case 'embedding':
      case 'rerank':
        return ModelTask.embedding;
      case 'audioTextToText':
      case 'asr':
        return ModelTask.asr;
      case 'textToSpeech':
      case 'tts':
        return ModelTask.tts;
      default:
        return ModelTask.chat;
    }
  }

  List<Modality> _parseModalities(List<dynamic>? list) {
    if (list == null || list.isEmpty) return const [Modality.text];
    final out = <Modality>[];
    for (final raw in list) {
      final m = Modality.fromString(raw as String?);
      if (m != null) out.add(m);
    }
    return out.isEmpty ? const [Modality.text] : out;
  }

  // ===========================================================================
  // I/O utilities
  // ===========================================================================

  Future<Map<String, dynamic>?> _readJsonObject(File file) async {
    try {
      final content = await file.readAsString();
      if (content.isEmpty) return null;
      final decoded = jsonDecode(content);
      if (decoded is! Map) {
        _logger.warning('跳过非对象结构的 JSON 文件: ${file.path}');
        return null;
      }
      return Map<String, dynamic>.from(decoded);
    } catch (e) {
      _logger.warning('读取 JSON 失败，跳过: ${file.path} ($e)');
      return null;
    }
  }

  /// Resolve the model directories that need to be scanned during the migration
  ///
  /// The default directory is `<appSupportDir>/models/`; if the user ever enabled a custom cache directory,
  /// it is also added to the scan list, so legacy JSON is not missed.
  Future<List<String>> _resolveModelsDirs(String appSupportPath) async {
    final dirs = <String>{path.join(appSupportPath, 'models')};

    final agentosDir = _agentosDirInHome();
    if (agentosDir != null) {
      final settingsFile = File(path.join(agentosDir, 'model_manager_settings.json'));
      if (await settingsFile.exists()) {
        try {
          final raw = jsonDecode(await settingsFile.readAsString());
          if (raw is Map) {
            final enabled = raw['customCacheDirEnabled'] == true;
            final custom = (raw['customCacheDir'] as String?)?.trim() ?? '';
            if (enabled && custom.isNotEmpty) {
              dirs.add(custom);
            }
          }
        } catch (e) {
          _logger.warning('解析 model_manager_settings.json 失败（忽略）: $e');
        }
      }
    }

    return dirs.where((d) => Directory(d).existsSync()).toList();
  }

  /// `~/.agentos/` (the legacy user configuration directory); returns null when the environment variable is missing.
  String? _agentosDirInHome() {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    if (home.isEmpty) return null;
    return path.join(home, '.agentos');
  }
}
