import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../../host/runtime_host.dart';
import '../../storage/hive_storage.dart';
import '../migration.dart';
import '../support_layout.dart';

/// 0.5.3：数据根换到 `com.litevar.agentos`，应用目录改名为 `app` / `iapp`
///
/// 流程：
/// 1. [importLegacyIfNeeded]（由 [MigrationRunner] 在版本循环前调用）整树导入
/// 2. [migrate] 就地改名 + JSON 绝对路径重写 + 确保目录存在
/// 3. [migrateAfterHive] 重写 Hive Box 内落在旧根下的绝对路径
class Migration053 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.5.3';

  @override
  String get description =>
      '数据根迁移至 com.litevar.agentos；bundled_apps→app、installed_apps→iapp';

  @override
  bool get requiresHive => false;

  @override
  Future<void> migrate(String appSupportPath) async {
    await _renameLegacyAppDirsInPlace(appSupportPath);
    await _rewriteJsonAbsolutePaths(appSupportPath);
    await Directory(SupportLayout.appDir(appSupportPath)).create(recursive: true);
    await Directory(SupportLayout.iappDir(appSupportPath)).create(recursive: true);
  }

  @override
  Future<void> migrateAfterHive(String appSupportPath) async {
    if (!HiveStorage.isInitialized) {
      _logger.warning('Migration053 migrateAfterHive: Hive 未初始化，跳过');
      return;
    }
    await _rewriteHiveAbsolutePaths(appSupportPath);
  }

  /// 未完成导入标记（放在 dataDir 同级，避免依赖半成品 dataDir）
  static String _importMarkerPath(String dataDir) {
    final parent = path.dirname(dataDir);
    final base = path.basename(dataDir);
    return path.join(parent, '.$base.importing_053');
  }

  /// 复制回退时的临时目录（同级，完成后 rename 到 dataDir）
  static String _importStagingPath(String dataDir) => '$dataDir.__importing_053';

  /// 将 legacy Support 整树导入到规范 [dataDir]（含目录改名）
  ///
  /// 幂等：无 legacy、或目标已有有效数据时跳过。
  ///
  /// Windows 大数据量关键：优先同卷整树 rename（瞬时完成）；失败时复制到
  /// staging 再原子晋升。导入完成前不打开 Hive / Kernel，失败可安全重试。
  static Future<void> importLegacyIfNeeded({
    required String dataDir,
    required List<String> legacyDataDirs,
  }) async {
    final marker = File(_importMarkerPath(dataDir));
    final stagingPath = _importStagingPath(dataDir);

    // 上次导入中断：清理半成品，允许重试（避免空 .hive 阻断后续迁入）
    if (await marker.exists()) {
      _logger.warning(
        'Migration053: 检测到未完成导入标记，清理半成品后重试: $dataDir',
      );
      await _deleteIfExists(Directory(dataDir));
      await _deleteIfExists(Directory(stagingPath));
      try {
        await marker.delete();
      } catch (_) {}
    }

    final legacy = await _findLegacySource(dataDir, legacyDataDirs);
    if (legacy == null) {
      _logger.info('Migration053: 无需从 legacy 导入');
      return;
    }

    if (await SupportLayout.hasMeaningfulData(dataDir)) {
      // 成功导入一定会删除 legacy。两者同时有数据 ⇒ 上次导入未完成
      // （Windows 大数据量逐项复制中断后的典型残留），应清理目标后重试，
      // 否则会永久卡在半成品沙盒 + Hive 未初始化。
      _logger.warning(
        'Migration053: 目标与 legacy 同时存在，视为未完成导入，'
        '清理目标后重试: dataDir=$dataDir legacy=$legacy',
      );
      await _deleteIfExists(Directory(dataDir));
      await _deleteIfExists(Directory(stagingPath));
    }

    // 空 dataDir 会阻断整树 rename，先去掉
    if (await Directory(dataDir).exists()) {
      if (!await _isDirectoryEmpty(dataDir)) {
        throw StateError(
          'Migration053: 目标目录非空但未识别为有效数据，拒绝覆盖: $dataDir',
        );
      }
      await Directory(dataDir).delete(recursive: true);
    }

    _logger.info('Migration053: 开始从 legacy 导入 $legacy → $dataDir');
    await Directory(path.dirname(dataDir)).create(recursive: true);
    await marker.writeAsString(
      jsonEncode({
        'legacy': legacy,
        'dataDir': dataDir,
        'startedAt': DateTime.now().toIso8601String(),
      }),
      flush: true,
    );

    try {
      await _importLegacyTree(legacy: legacy, dataDir: dataDir);
      if (await marker.exists()) {
        await marker.delete();
      }
      _logger.info('Migration053: legacy 导入完成');
    } catch (e, st) {
      _logger.severe('Migration053: legacy 导入失败，保留标记以便下次重试', e, st);
      rethrow;
    }
  }

  /// 导入策略：整树 rename → staging 复制晋升 → 逐项迁入
  static Future<void> _importLegacyTree({
    required String legacy,
    required String dataDir,
  }) async {
    final stagingPath = _importStagingPath(dataDir);

    // 1) 同卷整树 rename：模型再多也是瞬时的（Windows 尤为关键）
    try {
      await Directory(legacy).rename(dataDir);
      _logger.info('Migration053: 整树 rename 成功 $legacy → $dataDir');
      return;
    } catch (e) {
      _logger.warning('Migration053: 整树 rename 失败，尝试 staging 复制: $e');
    }

    // 2) 复制到 staging，完成后再 rename 晋升，避免半成品 dataDir 被当成有效数据
    await _deleteIfExists(Directory(stagingPath));
    try {
      await _copyDirectoryRecursive(Directory(legacy), Directory(stagingPath));
      await Directory(stagingPath).rename(dataDir);
      _logger.info('Migration053: staging 晋升成功 → $dataDir');
      await _deleteLegacyRoot(legacy);
      return;
    } catch (e) {
      _logger.warning('Migration053: staging 路径失败，回退逐项迁入: $e');
      await _deleteIfExists(Directory(stagingPath));
      await _deleteIfExists(Directory(dataDir));
    }

    // 3) 最后手段：逐项迁入（边迁边改名 app/iapp）
    await Directory(dataDir).create(recursive: true);
    await _moveTreeWithAppDirRename(legacy, dataDir);
    await _deleteLegacyRoot(legacy);
  }

  static Future<String?> _findLegacySource(
    String dataDir,
    List<String> legacyDataDirs,
  ) async {
    final dataNorm = path.normalize(dataDir);
    for (final candidate in legacyDataDirs) {
      final legacyNorm = path.normalize(candidate);
      if (path.equals(legacyNorm, dataNorm)) continue;
      if (!await SupportLayout.hasMeaningfulData(legacyNorm)) continue;
      return legacyNorm;
    }
    return null;
  }

  static Future<bool> _isDirectoryEmpty(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return true;
    await for (final _ in dir.list(followLinks: false)) {
      return false;
    }
    return true;
  }

  static Future<void> _deleteIfExists(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) {
        await entity.delete(recursive: true);
      }
    } catch (e) {
      _logger.warning('清理失败 ${entity.path}: $e');
    }
  }

  static Future<void> _moveTreeWithAppDirRename(
    String legacyDir,
    String dataDir,
  ) async {
    final root = Directory(legacyDir);
    await for (final entity in root.list(followLinks: false)) {
      final name = path.basename(entity.path);
      if (name == '.' || name == '..') continue;

      final targetName = switch (name) {
        SupportLayout.legacyBundledAppsDirName => SupportLayout.appDirName,
        SupportLayout.legacyInstalledAppsDirName => SupportLayout.iappDirName,
        _ => name,
      };
      final destPath = path.join(dataDir, targetName);

      if (entity is Directory) {
        await _moveDirectory(entity, Directory(destPath));
      } else if (entity is File) {
        await Directory(path.dirname(destPath)).create(recursive: true);
        await _moveFile(entity, File(destPath));
      }
    }
  }

  static Future<void> _moveDirectory(Directory source, Directory dest) async {
    if (await dest.exists()) {
      await for (final _ in dest.list(followLinks: false)) {
        throw StateError('Migration053: 目标目录非空，无法迁入: ${dest.path}');
      }
      await dest.delete();
    }
    try {
      await source.rename(dest.path);
      _logger.info('rename 目录: ${source.path} → ${dest.path}');
    } catch (e) {
      _logger.warning('rename 目录失败，改为复制: ${source.path} ($e)');
      await _copyDirectoryRecursive(source, dest);
      await source.delete(recursive: true);
    }
  }

  static Future<void> _moveFile(File source, File dest) async {
    if (await dest.exists()) {
      throw StateError('Migration053: 目标文件已存在: ${dest.path}');
    }
    try {
      await source.rename(dest.path);
    } catch (e) {
      _logger.warning('rename 文件失败，改为复制: ${source.path} ($e)');
      await source.copy(dest.path);
      await source.delete();
    }
  }

  static Future<void> _deleteLegacyRoot(String legacyDir) async {
    final source = Directory(legacyDir);
    if (!await source.exists()) return;

    try {
      await source.delete(recursive: true);
      _logger.info('已删除 legacy 目录: $legacyDir');
    } catch (e) {
      _logger.warning('删除 legacy 目录失败: $legacyDir ($e)');
      rethrow;
    }
  }

  static Future<void> _copyDirectoryRecursive(
    Directory source,
    Directory destination,
  ) async {
    await destination.create(recursive: true);
    await for (final entity in source.list(followLinks: false)) {
      final newPath = path.join(destination.path, path.basename(entity.path));
      if (entity is Directory) {
        await _copyDirectoryRecursive(entity, Directory(newPath));
      } else if (entity is File) {
        await entity.copy(newPath);
      }
    }
  }

  Future<void> _renameLegacyAppDirsInPlace(String dataDir) async {
    await _renameDirIfNeeded(
      path.join(dataDir, SupportLayout.legacyBundledAppsDirName),
      SupportLayout.appDir(dataDir),
    );
    await _renameDirIfNeeded(
      path.join(dataDir, SupportLayout.legacyInstalledAppsDirName),
      SupportLayout.iappDir(dataDir),
    );
  }

  Future<void> _renameDirIfNeeded(String fromPath, String toPath) async {
    final from = Directory(fromPath);
    if (!await from.exists()) return;

    final to = Directory(toPath);
    if (await to.exists()) {
      await for (final _ in to.list(followLinks: false)) {
        throw StateError(
          'Migration053: 无法改名 $fromPath → $toPath（目标非空）',
        );
      }
      await to.delete();
    }

    try {
      await from.rename(toPath);
      _logger.info('就地改名: $fromPath → $toPath');
    } catch (e) {
      _logger.warning('就地 rename 失败，改为复制: $e');
      await _copyDirectoryRecursive(from, to);
      await from.delete(recursive: true);
    }
  }

  Future<void> _rewriteJsonAbsolutePaths(String dataDir) async {
    final legacies = await _collectLegacyPrefixes(dataDir);

    final appsJson = File(path.join(SupportLayout.iappDir(dataDir), 'apps.json'));
    if (await appsJson.exists()) {
      await _rewriteJsonFile(appsJson, dataDir, legacies);
    }

    // 兼容尚未改名的旧路径
    final legacyAppsJson = File(
      path.join(dataDir, SupportLayout.legacyInstalledAppsDirName, 'apps.json'),
    );
    if (await legacyAppsJson.exists()) {
      await _rewriteJsonFile(legacyAppsJson, dataDir, legacies);
    }

    for (final rootName in [
      SupportLayout.appDirName,
      SupportLayout.iappDirName,
      SupportLayout.legacyBundledAppsDirName,
      SupportLayout.legacyInstalledAppsDirName,
    ]) {
      final root = Directory(path.join(dataDir, rootName));
      if (!await root.exists()) continue;
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        if (path.basename(entity.path) != 'app.json') continue;
        await _rewriteJsonFile(entity, dataDir, legacies);
      }
    }

    final downloadStates = File(
      path.join(dataDir, 'models', '.download_states.json'),
    );
    if (await downloadStates.exists()) {
      await _rewriteJsonFile(downloadStates, dataDir, legacies);
    }
  }

  Future<List<String>> _collectLegacyPrefixes(String dataDir) async {
    final result = <String>{};

    if (RuntimeEnv.isBound) {
      result.addAll(RuntimeEnv.legacyDataDirs);
    }

    // 同级可能残留的旧 bundle 目录名，用于路径重写匹配
    final parent = path.dirname(dataDir);
    try {
      final parentDir = Directory(parent);
      if (await parentDir.exists()) {
        await for (final entity in parentDir.list(followLinks: false)) {
          if (entity is! Directory) continue;
          final name = path.basename(entity.path);
          if (name.contains('agentos') &&
              name != SupportLayout.rootFolderName) {
            result.add(entity.path);
          }
        }
      }
    } catch (_) {}

    // 约定旧根路径前缀：迁移后旧根已删除，但持久化数据里仍可能残留旧绝对路径
    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA'];
      if (appData != null) {
        result.add(
          path.join(appData, 'com.litevar.agentos.desktop', 'AgentOS Desktop'),
        );
      }
    } else {
      result.add(
        path.join(parent, 'com.litevar.agentos.desktop.agentosDesktop'),
      );
    }

    result.removeWhere((p) => path.equals(path.normalize(p), path.normalize(dataDir)));
    return result.toList();
  }

  Future<void> _rewriteJsonFile(
    File file,
    String dataDir,
    List<String> legacies,
  ) async {
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      final rewritten = _rewriteJsonNode(decoded, dataDir, legacies);
      if (rewritten.changed) {
        await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(rewritten.value),
        );
        _logger.info('已重写 JSON 路径: ${file.path}');
      }
    } catch (e) {
      _logger.warning('重写 JSON 失败 ${file.path}: $e');
    }
  }

  _RewriteResult _rewriteJsonNode(
    dynamic node,
    String dataDir,
    List<String> legacies,
  ) {
    if (node is Map) {
      var changed = false;
      final out = <String, dynamic>{};
      node.forEach((key, value) {
        final r = _rewriteJsonNode(value, dataDir, legacies);
        out['$key'] = r.value;
        changed = changed || r.changed;
      });
      return _RewriteResult(out, changed);
    }
    if (node is List) {
      var changed = false;
      final out = <dynamic>[];
      for (final item in node) {
        final r = _rewriteJsonNode(item, dataDir, legacies);
        out.add(r.value);
        changed = changed || r.changed;
      }
      return _RewriteResult(out, changed);
    }
    if (node is String) {
      final next = SupportLayout.rewriteAbsolutePath(
        node,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      if (next != null && next != node) {
        return _RewriteResult(next, true);
      }
    }
    return _RewriteResult(node, false);
  }

  Future<void> _rewriteHiveAbsolutePaths(String dataDir) async {
    final legacies = await _collectLegacyPrefixes(dataDir);

    // imported_models
    final imported = HiveStorage.importedModelsBox;
    for (final key in imported.keys) {
      final record = imported.get(key);
      if (record == null) continue;
      final filePath = SupportLayout.rewriteAbsolutePath(
        record.filePath,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      final mmproj = SupportLayout.rewriteAbsolutePath(
        record.mmprojPath,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      final vocoder = SupportLayout.rewriteAbsolutePath(
        record.vocoderPath,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      if (filePath != record.filePath ||
          mmproj != record.mmprojPath ||
          vocoder != record.vocoderPath) {
        await imported.put(
          key,
          record.copyWith(
            filePath: filePath ?? record.filePath,
            mmprojPath: mmproj,
            vocoderPath: vocoder,
          ),
        );
      }
    }

    // model_manager_settings.customCacheDir
    final settings = HiveStorage.modelManagerSettingsBox;
    final customDir = settings.get('customCacheDir');
    if (customDir is String && customDir.isNotEmpty) {
      final next = SupportLayout.rewriteAbsolutePath(
        customDir,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      if (next != null && next != customDir) {
        await settings.put('customCacheDir', next);
      }
    }

    // system_prefs wallpaper / nearby save dir
    final prefs = HiveStorage.systemPrefsBox;
    final wallpaperCurrent = prefs.get('wallpaper.current');
    if (wallpaperCurrent is String) {
      final next = SupportLayout.rewriteAbsolutePath(
        wallpaperCurrent,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      if (next != null && next != wallpaperCurrent) {
        await prefs.put('wallpaper.current', next);
      }
    }
    final localsRaw = prefs.get('wallpaper.locals');
    if (localsRaw is List) {
      final locals = localsRaw.whereType<String>().toList();
      var changed = false;
      final nextLocals = <String>[];
      for (final item in locals) {
        final next = SupportLayout.rewriteAbsolutePath(
          item,
          newDataDir: dataDir,
          legacyDataDirs: legacies,
        );
        nextLocals.add(next ?? item);
        if (next != null && next != item) changed = true;
      }
      if (changed) {
        await prefs.put('wallpaper.locals', nextLocals);
      }
    }
    final saveDir = prefs.get('nearby_transfer.save_dir');
    if (saveDir is String && saveDir.isNotEmpty) {
      final next = SupportLayout.rewriteAbsolutePath(
        saveDir,
        newDataDir: dataDir,
        legacyDataDirs: legacies,
      );
      if (next != null && next != saveDir) {
        await prefs.put('nearby_transfer.save_dir', next);
      }
    }

    // transfer_history：值为 JSON 字符串
    final history = HiveStorage.transferHistoryBox;
    for (final key in history.keys) {
      final raw = history.get(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        final rewritten = _rewriteJsonNode(decoded, dataDir, legacies);
        if (rewritten.changed) {
          await history.put(key, jsonEncode(rewritten.value));
        }
      } catch (e) {
        _logger.warning('重写 transfer_history 失败 key=$key: $e');
      }
    }

    _logger.info('Migration053: Hive 绝对路径重写完成');
  }
}

class _RewriteResult {
  final dynamic value;
  final bool changed;

  _RewriteResult(this.value, this.changed);
}
