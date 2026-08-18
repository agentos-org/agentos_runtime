import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../../host/runtime_host.dart';
import '../../storage/hive_storage.dart';
import '../migration.dart';
import '../support_layout.dart';

/// 0.5.3：数据根 / cache 根换到 `com.litevar.agentos`，应用目录改名为 `app` / `iapp`
///
/// 流程：
/// 1. [importLegacyIfNeeded] 整树导入；失败则先搬核心目录，沙盒应用最后
/// 2. [importLegacyCacheIfNeeded] 整棵 cache 换根（Windows 取消 Product 层）
/// 3. [migrate] 就地改名 + JSON 绝对路径重写 + 确保目录存在
/// 4. [migrateAfterHive] 重写 Hive Box 内落在旧根下的绝对路径
class Migration053 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.5.3';

  @override
  String get description =>
      '数据根/cache 根迁移至 com.litevar.agentos；bundled_apps→app、installed_apps→iapp';

  @override
  bool get requiresHive => false;

  @override
  Future<void> migrate(String appSupportPath) async {
    try {
      await _renameLegacyAppDirsInPlace(appSupportPath);
    } catch (e, st) {
      _logger.warning('Migration053: 就地改名跳过部分目录', e, st);
    }
    try {
      await _rewriteJsonAbsolutePaths(appSupportPath);
    } catch (e, st) {
      _logger.warning('Migration053: JSON 路径重写跳过部分文件', e, st);
    }
    try {
      await Directory(SupportLayout.appDir(appSupportPath)).create(recursive: true);
      await Directory(SupportLayout.iappDir(appSupportPath)).create(recursive: true);
    } catch (e) {
      _logger.warning('Migration053: 创建 app/iapp 目录失败（可忽略）: $e');
    }
  }

  @override
  Future<void> migrateAfterHive(String appSupportPath) async {
    if (!HiveStorage.isInitialized) {
      _logger.warning('Migration053 migrateAfterHive: Hive 未初始化，跳过');
      return;
    }
    try {
      await _rewriteHiveAbsolutePaths(appSupportPath);
    } catch (e, st) {
      _logger.warning('Migration053 migrateAfterHive: 跳过部分 Hive 路径重写', e, st);
    }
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
  /// 幂等：无 legacy 时跳过。
  ///
  /// **数据安全原则**：
  /// - 中途失败不得销毁「唯一副本」（禁止先 MOVE 再失败后删目标重试）
  /// - 拷贝/移动成功后源删除失败视为垃圾残留，不阻断导入
  /// - 无论导入是否完全成功，都以新根继续启动，并由 runner 将 0.5.3 标为完成
  /// - 新根已有 `hive_storage` 时以新路径为准：补齐旧根缺失项后启动，不再回滚
  /// - 整树 rename 失败后先搬核心顶层目录并晋升；`bundled_apps` / `installed_apps` 放到最后
  static Future<void> importLegacyIfNeeded({
    required String dataDir,
    required List<String> legacyDataDirs,
  }) async {
    try {
      await _importLegacyIfNeededImpl(
        dataDir: dataDir,
        legacyDataDirs: legacyDataDirs,
      );
    } catch (e, st) {
      // 任何未预料异常都不得阻断启动；尽量确保新根目录可用
      _logger.warning(
        'Migration053: 导入过程异常，跳过并以新根继续: $dataDir',
        e,
        st,
      );
      try {
        await _ensureDirectoryPath(dataDir);
        await Directory(dataDir).create(recursive: true);
      } catch (_) {}
    }
  }

  static Future<void> _importLegacyIfNeededImpl({
    required String dataDir,
    required List<String> legacyDataDirs,
  }) async {
    final marker = File(_importMarkerPath(dataDir));
    final stagingPath = _importStagingPath(dataDir);

    final legacyPeek = await _findLegacySource(dataDir, legacyDataDirs);
    final stagingExists = await _directoryExists(stagingPath);

    // staging 已有核心数据、新根还没有：先晋升，避免回滚
    if (stagingExists &&
        await _hasCoreData(stagingPath) &&
        !await _hasCoreData(dataDir)) {
      _logger.warning('Migration053: staging 已有 hive_storage，晋升到新根');
      if (await _directoryExists(dataDir) &&
          !await _isDirectoryEmpty(dataDir)) {
        await _mergeMissingFrom(source: stagingPath, dest: dataDir);
        await _deleteIfExists(Directory(stagingPath));
      } else {
        await _deleteIfExists(Directory(dataDir));
        if (!await _tryRenameDirectory(
          stagingPath,
          dataDir,
          label: 'staging 核心晋升',
        )) {
          await _mergeMissingFrom(source: stagingPath, dest: dataDir);
          await _deleteIfExists(Directory(stagingPath));
        }
      }
    }

    // 新根已有 hive_storage：以新路径为准，不再回滚；有旧根残留则补拷缺失项
    if (await _hasCoreData(dataDir)) {
      final hasLeftover = legacyPeek != null ||
          await _directoryExists(stagingPath) ||
          await _fileExists(marker.path);
      if (hasLeftover) {
        await _commitToNewRoot(
          dataDir: dataDir,
          legacy: legacyPeek,
          stagingPath: stagingPath,
          marker: marker,
        );
      } else {
        _logger.info('Migration053: 新根已有 hive_storage，无需从 legacy 导入');
      }
      return;
    }

    // 未完成导入 / 双根并存 / 残留 staging：先救回独有数据，再清理半成品重试
    final needsRescueCleanup = await _fileExists(marker.path) ||
        await _directoryExists(stagingPath) ||
        (legacyPeek != null && await SupportLayout.hasMeaningfulData(dataDir));
    if (needsRescueCleanup) {
      _logger.warning(
        'Migration053: 检测到未完成导入，先救回半成品再重试: dataDir=$dataDir',
      );
      if (legacyPeek != null) {
        await _rescuePartialImportToLegacy(
          dataDir: dataDir,
          legacy: legacyPeek,
        );
        await _rescuePartialImportToLegacy(
          dataDir: stagingPath,
          legacy: legacyPeek,
        );
        await _deleteIfExists(Directory(dataDir));
        await _deleteIfExists(Directory(stagingPath));
      } else if (stagingExists) {
        if (await SupportLayout.hasMeaningfulData(stagingPath)) {
          if (!await SupportLayout.hasMeaningfulData(dataDir)) {
            await _tryRenameDirectory(
              stagingPath,
              dataDir,
              label: 'staging 恢复晋升',
            );
          } else {
            await _copyTree(stagingPath, dataDir);
          }
        }
        await _deleteIfExists(Directory(stagingPath));
      }
      try {
        if (await _fileExists(marker.path)) await marker.delete();
      } catch (_) {}
    }

    final legacy = await _findLegacySource(dataDir, legacyDataDirs);
    if (legacy == null) {
      _logger.info('Migration053: 无需从 legacy 导入');
      return;
    }

    if (await _fileExists(dataDir)) {
      await _ensureDirectoryPath(dataDir);
    } else if (await _directoryExists(dataDir)) {
      if (!await _isDirectoryEmpty(dataDir)) {
        await _rescuePartialImportToLegacy(dataDir: dataDir, legacy: legacy);
        await _deleteIfExists(Directory(dataDir));
      } else {
        await _deleteIfExists(Directory(dataDir));
      }
    }

    _logger.info('Migration053: 开始从 legacy 导入 $legacy → $dataDir');
    try {
      await Directory(path.dirname(dataDir)).create(recursive: true);
      await marker.writeAsString(
        jsonEncode({
          'legacy': legacy,
          'dataDir': dataDir,
          'startedAt': DateTime.now().toIso8601String(),
        }),
        flush: true,
      );
    } catch (e) {
      _logger.warning('Migration053: 写入导入标记失败，继续导入: $e');
    }

    try {
      await _importLegacyTree(legacy: legacy, dataDir: dataDir);
      try {
        if (await _fileExists(marker.path)) await marker.delete();
      } catch (_) {}
      _logger.info('Migration053: legacy 导入完成');
    } catch (e, st) {
      _logger.warning(
        'Migration053: 导入未完全成功，仍以新根继续启动: $dataDir',
        e,
        st,
      );
      try {
        await _ensureDirectoryPath(dataDir);
        await Directory(dataDir).create(recursive: true);
        await _commitToNewRoot(
          dataDir: dataDir,
          legacy: legacy,
          stagingPath: stagingPath,
          marker: marker,
        );
      } catch (commitErr, commitSt) {
        _logger.warning(
          'Migration053: 失败后补合并也跳过: $dataDir',
          commitErr,
          commitSt,
        );
      }
    }
  }

  /// 将旧 cache 整树导入到规范 cache 根（与数据根同名）
  ///
  /// - macOS/Linux: `{Caches}/com.litevar.agentos.desktop.agentosDesktop`
  ///   → `{Caches}/com.litevar.agentos`
  /// - Windows: `%LOCALAPPDATA%\com.litevar.agentos.desktop\AgentOS Desktop`
  ///   → `%LOCALAPPDATA%\com.litevar.agentos`（取消 Product 层，内容上提一层）
  ///
  /// 幂等、失败不抛。应在打开日志文件句柄之前调用，以便同盘 rename 把当天日志接着写。
  static Future<void> importLegacyCacheIfNeeded({
    required String cacheDir,
    List<String> legacyCacheDirs = const [],
  }) async {
    try {
      final destNorm = path.normalize(cacheDir);
      final seen = <String>{};
      final candidates = legacyCacheDirs.isNotEmpty
          ? legacyCacheDirs
          : SupportLayout.knownLegacyCacheDirs();

      for (final candidate in candidates) {
        final legacyRoot = path.normalize(candidate);
        if (!seen.add(legacyRoot)) continue;
        if (path.equals(legacyRoot, destNorm)) continue;
        if (!await _directoryExists(legacyRoot)) continue;

        if (await _isDirectoryEmpty(legacyRoot)) {
          await _deleteIfExists(Directory(legacyRoot));
          await _deleteEmptyCacheAncestors(
            legacyRoot,
            stopAt: path.dirname(destNorm),
          );
          continue;
        }

        _logger.info('Migration053: 导入 cache $legacyRoot → $destNorm');
        await Directory(path.dirname(destNorm)).create(recursive: true);

        if (!await _directoryExists(destNorm) ||
            await _isDirectoryEmpty(destNorm)) {
          await _deleteIfExists(Directory(destNorm));
          if (await _tryRenameDirectory(
            legacyRoot,
            destNorm,
            label: 'cache 根',
          )) {
            await _deleteEmptyCacheAncestors(
              legacyRoot,
              stopAt: path.dirname(destNorm),
            );
            continue;
          }
        }

        await Directory(destNorm).create(recursive: true);
        await _copyMissingTree(legacyRoot, destNorm);
        await _deleteLegacyRootBestEffort(legacyRoot);
        await _deleteEmptyCacheAncestors(
          legacyRoot,
          stopAt: path.dirname(destNorm),
        );
      }
    } catch (e, st) {
      _logger.warning('Migration053: cache 目录迁移失败（可忽略）', e, st);
    }
  }

  /// 新根是否已有可启动的核心数据（`hive_storage` 下至少有一个文件）
  static Future<bool> _hasCoreData(String dirPath) async {
    final hivePath = path.join(dirPath, 'hive_storage');
    if (!await _directoryExists(hivePath)) return false;
    final hive = await _resolveDirectory(hivePath);
    if (hive == null) return false;
    try {
      await for (final entity in hive.list(recursive: true, followLinks: false)) {
        if (entity is File) return true;
      }
    } catch (_) {}
    return false;
  }

  /// 以新根为准：把旧根 / staging 中新根没有的项补进来，然后继续用新路径
  static Future<void> _commitToNewRoot({
    required String dataDir,
    required String? legacy,
    required String stagingPath,
    required File marker,
  }) async {
    _logger.warning(
      'Migration053: 新根已有 hive_storage，以新路径为准启动: $dataDir',
    );
    try {
      if (await _directoryExists(stagingPath)) {
        await _mergeMissingFrom(source: stagingPath, dest: dataDir);
        await _deleteIfExists(Directory(stagingPath));
      }
      if (legacy != null) {
        await _mergeMissingFrom(source: legacy, dest: dataDir);
        await pruneLegacyKeepingUncopied(legacy: legacy, dest: dataDir);
      }
    } catch (e, st) {
      _logger.warning('Migration053: 补合并跳过部分内容: $dataDir', e, st);
    }
    try {
      if (await _fileExists(marker.path)) await marker.delete();
    } catch (_) {}
  }

  /// 把 [source] 中目标尚不存在的文件/目录补到 [dest]；目标已有的以新根为准不覆盖
  static Future<void> _mergeMissingFrom({
    required String source,
    required String dest,
  }) async {
    if (!await _directoryExists(source)) return;
    final srcRoot = await _resolveDirectory(source);
    if (srcRoot == null) return;
    try {
      await Directory(dest).create(recursive: true);
    } catch (e) {
      _logger.warning('Migration053: 无法创建目标目录 $dest，跳过补合并: $e');
      return;
    }

    final List<FileSystemEntity> children;
    try {
      children = await srcRoot.list(followLinks: false).toList();
    } catch (e) {
      _logger.warning('Migration053: 无法列举源目录 $source，跳过: $e');
      return;
    }

    for (final entity in children) {
      try {
        final name = path.basename(_stripLongPrefix(entity.path));
        if (name == '.' || name == '..') continue;
        final fromPath = path.join(source, name);
        final toPath = await _resolveDestCounterpart(
          destParent: dest,
          legacyName: name,
        );

        if (entity is Directory) {
          if (!await _directoryExists(toPath)) {
            _logger.info('Migration053: 补入目录 $fromPath → $toPath');
            try {
              await Directory(_fsPath(fromPath)).rename(_fsPath(toPath));
            } catch (_) {
              await _copyTree(fromPath, toPath);
            }
          } else {
            await _mergeMissingFrom(source: fromPath, dest: toPath);
          }
        } else if (entity is File) {
          if (!await _fileExists(toPath)) {
            try {
              await File(_fsPath(fromPath)).copy(_fsPath(toPath));
            } catch (e) {
              _logger.warning('Migration053: 补入文件失败 $fromPath: $e');
            }
          } else {
            // 目标已有但明显更小：视为半成品，用源覆盖，避免 dest-wins 留下截断的 hive
            try {
              final srcLen = await File(_fsPath(fromPath)).length();
              final destLen = await File(_fsPath(toPath)).length();
              if (srcLen > destLen) {
                await File(_fsPath(fromPath)).copy(_fsPath(toPath));
              }
            } catch (e) {
              _logger.warning('Migration053: 比较/覆盖半成品失败 $fromPath: $e');
            }
          }
        }
      } catch (e) {
        _logger.warning(
          'Migration053: 补合并跳过项 ${entity.path}: $e',
        );
      }
    }
  }

  /// 把 dataDir 中 legacy 缺少的顶层项救回，避免重试删目标时丢唯一副本
  static Future<void> _rescuePartialImportToLegacy({
    required String dataDir,
    required String legacy,
  }) async {
    if (!await _directoryExists(dataDir)) return;
    final srcRoot = await _resolveDirectory(dataDir);
    if (srcRoot == null) return;
    try {
      await Directory(legacy).create(recursive: true);
    } catch (e) {
      _logger.warning('Migration053: 无法创建 legacy 目录 $legacy，跳过救回: $e');
      return;
    }

    final List<FileSystemEntity> children;
    try {
      children = await srcRoot.list(followLinks: false).toList();
    } catch (e) {
      _logger.warning('Migration053: 无法列举半成品目录 $dataDir，跳过救回: $e');
      return;
    }

    for (final entity in children) {
      try {
        final name = path.basename(_stripLongPrefix(entity.path));
        if (name == '.' || name == '..') continue;

        final legacyName = switch (name) {
          SupportLayout.appDirName => SupportLayout.legacyBundledAppsDirName,
          SupportLayout.iappDirName => SupportLayout.legacyInstalledAppsDirName,
          _ => name,
        };
        final fromPath = path.join(dataDir, name);
        final toPath = path.join(legacy, legacyName);

        if (entity is Directory) {
          if (!await _directoryExists(toPath)) {
            _logger.info('Migration053: 救回目录 $fromPath → $toPath');
            try {
              await Directory(_fsPath(fromPath)).rename(_fsPath(toPath));
            } catch (_) {
              final result = await _copyTree(fromPath, toPath);
              if (result.ok) {
                await _deleteLegacyRootBestEffort(fromPath);
              } else {
                _logger.warning('Migration053: 无法救回目录 $fromPath，跳过');
              }
            }
          } else {
            _logger.info('Migration053: 合并半成品目录 $fromPath → $toPath');
            await _copyTree(fromPath, toPath);
          }
        } else if (entity is File) {
          if (!await _fileExists(toPath)) {
            _logger.info('Migration053: 救回文件 $fromPath → $toPath');
            try {
              await File(_fsPath(fromPath)).rename(_fsPath(toPath));
            } catch (_) {
              try {
                await File(_fsPath(fromPath)).copy(_fsPath(toPath));
              } catch (e) {
                _logger.warning('Migration053: 无法救回文件 $fromPath，跳过: $e');
              }
            }
          }
        }
      } catch (e) {
        _logger.warning('Migration053: 救回跳过项 ${entity.path}: $e');
      }
    }
  }

  /// 导入策略：整树 rename → 先搬核心顶层目录并晋升 → 最后再迁沙盒应用
  static Future<void> _importLegacyTree({
    required String legacy,
    required String dataDir,
  }) async {
    final stagingPath = _importStagingPath(dataDir);

    /// [hadPartialSkip] 时只清掉已成功落在 [dataDir] 的项，legacy 仅留未拷贝内容
    Future<void> finalizeSuccess({required bool hadPartialSkip}) async {
      if (hadPartialSkip) {
        await pruneLegacyKeepingUncopied(legacy: legacy, dest: dataDir);
      } else {
        await _deleteLegacyRootBestEffort(legacy);
      }
    }

    if (await _tryRenameDirectory(legacy, dataDir, label: '整树')) {
      return;
    }
    if (await _tryRenameDirectory(legacy, dataDir, label: '整树重试')) {
      return;
    }

    _logger.warning(
      'Migration053: 整树 rename 仍失败，改为先搬核心目录，沙盒应用放到最后',
    );

    // 上次可能已把部分顶层目录 rename 进 staging，先救回再重建
    await _rescuePartialImportToLegacy(dataDir: stagingPath, legacy: legacy);
    await _deleteIfExists(Directory(stagingPath));
    await _ensureDirectoryPath(dataDir);
    await _deleteIfExists(Directory(dataDir));

    var hadPartialSkip = false;

    final coreResult = await _stageByTopLevelRenameOrCopy(
      legacy: legacy,
      dest: stagingPath,
      sandboxContainers: false,
    );
    if (!coreResult.ok) {
      _logger.warning(
        'Migration053: 无法搬到 staging，仍以新根继续: $stagingPath',
      );
      await _ensureDirectoryPath(dataDir);
      await Directory(dataDir).create(recursive: true);
      await _mergeMissingFrom(source: legacy, dest: dataDir);
      if (await _directoryExists(stagingPath)) {
        await _mergeMissingFrom(source: stagingPath, dest: dataDir);
        await _deleteIfExists(Directory(stagingPath));
      }
      hadPartialSkip = true;
    } else {
      hadPartialSkip = coreResult.partialSkip;

      final coreStaged = await _directoryExists(stagingPath) &&
          !await _isDirectoryEmpty(stagingPath);
      if (coreStaged) {
        if (!await _tryRenameDirectory(
          stagingPath,
          dataDir,
          label: 'staging 晋升',
        )) {
          final promoteResult = await _copyTree(stagingPath, dataDir);
          if (!promoteResult.ok) {
            _logger.warning(
              'Migration053: staging 无法完整晋升到 $dataDir，合并已有内容',
            );
            await _mergeMissingFrom(source: stagingPath, dest: dataDir);
            hadPartialSkip = true;
          } else {
            hadPartialSkip = hadPartialSkip || promoteResult.partialSkip;
          }
          await _deleteIfExists(Directory(stagingPath));
        }
      } else {
        await _ensureDirectoryPath(dataDir);
        await Directory(dataDir).create(recursive: true);
        await _deleteIfExists(Directory(stagingPath));
      }
    }

    final appResult = await _stageByTopLevelRenameOrCopy(
      legacy: legacy,
      dest: dataDir,
      sandboxContainers: true,
    );
    if (!appResult.ok) {
      _logger.warning(
        'Migration053: 沙盒应用未能迁入新根，核心数据已在 $dataDir，将保留旧路径应用',
      );
      hadPartialSkip = true;
    } else {
      hadPartialSkip = hadPartialSkip || appResult.partialSkip;
    }

    await finalizeSuccess(hadPartialSkip: hadPartialSkip);
  }

  /// 按顶层项搬入 [dest]：同卷且未被锁则 rename（大目录几乎瞬时）；
  /// 失败再 copy，源仍保留。
  ///
  /// [sandboxContainers] 为 false 时只搬核心数据（hive / models / 配置等）；
  /// 为 true 时只搬 `bundled_apps` / `installed_apps`（及已改名的 `app` / `iapp`）。
  /// 沙盒容器整目录 rename 失败后，对其中每个应用再走 rename → copy，
  /// 避免单个被锁应用拖慢整棵 `bundled_apps` / `installed_apps`。
  static Future<({bool ok, bool partialSkip})> _stageByTopLevelRenameOrCopy({
    required String legacy,
    required String dest,
    required bool sandboxContainers,
  }) async {
    try {
      await Directory(_fsPath(dest)).create(recursive: true);
    } catch (e) {
      _logger.warning('Migration053: 无法创建目标 $dest，跳过顶层搬迁: $e');
      return (ok: false, partialSkip: true);
    }
    var anyOk = false;
    var partialSkip = false;
    var hadMatch = false;

    final children = await _listDirectChildren(legacy);
    for (final entity in children) {
      try {
        final name = path.basename(_stripLongPrefix(entity.path));
        if (name == '.' || name == '..') continue;
        if (_isSandboxAppContainerName(name) != sandboxContainers) continue;
        hadMatch = true;

        final fromPath = path.join(legacy, name);
        final toPath = await _resolveDestCounterpart(
          destParent: dest,
          legacyName: name,
        );

        if (entity is Directory) {
          final destExists = await _directoryExists(toPath);
          if (!destExists &&
              await _tryRenameDirectory(fromPath, toPath, label: '顶层 $name')) {
            anyOk = true;
            continue;
          }
          if (sandboxContainers) {
            _logger.info(
              destExists
                  ? 'Migration053: 目标已有 $toPath，按应用 rename/copy'
                  : 'Migration053: 顶层 $name rename 失败，按应用 rename/copy',
            );
            final moved = await _moveSandboxAppsRenameOrCopy(
              legacyContainer: fromPath,
              destContainer: toPath,
            );
            if (moved.ok) {
              anyOk = true;
            }
            partialSkip = partialSkip || moved.partialSkip || !moved.ok;
            continue;
          }
          _logger.info('Migration053: 顶层 $name rename 失败，改为复制该子树');
          final copied = await _copyTree(fromPath, toPath);
          if (copied.ok) {
            anyOk = true;
            partialSkip = partialSkip || copied.partialSkip;
          } else {
            partialSkip = true;
            _logger.warning('Migration053: 顶层目录复制失败，保留原路径: $fromPath');
          }
        } else if (entity is File) {
          try {
            await File(_fsPath(fromPath)).rename(_fsPath(toPath));
            anyOk = true;
          } catch (_) {
            try {
              await File(_fsPath(fromPath)).copy(_fsPath(toPath));
              anyOk = true;
            } catch (e) {
              partialSkip = true;
              _logger.warning('Migration053: 顶层文件跳过 $fromPath: $e');
            }
          }
        }
      } catch (e) {
        partialSkip = true;
        _logger.warning('Migration053: 顶层项跳过 ${entity.path}: $e');
      }
    }

    if (!hadMatch) {
      return (ok: true, partialSkip: false);
    }
    final staged =
        await _directoryExists(dest) && !await _isDirectoryEmpty(dest);
    return (ok: anyOk && staged, partialSkip: partialSkip);
  }

  /// 沙盒容器内每个应用 / 旁路文件：先 rename，失败再 copy。
  static Future<({bool ok, bool partialSkip})> _moveSandboxAppsRenameOrCopy({
    required String legacyContainer,
    required String destContainer,
  }) async {
    try {
      await Directory(_fsPath(destContainer)).create(recursive: true);
    } catch (e) {
      _logger.warning(
        'Migration053: 无法创建沙盒目标 $destContainer，跳过: $e',
      );
      return (ok: false, partialSkip: true);
    }
    var anyOk = false;
    var partialSkip = false;
    var hadMatch = false;

    final children = await _listDirectChildren(legacyContainer);
    for (final entity in children) {
      try {
        final name = path.basename(_stripLongPrefix(entity.path));
        if (name == '.' || name == '..') continue;
        hadMatch = true;
        final fromPath = path.join(legacyContainer, name);
        final toPath = path.join(destContainer, name);

        if (entity is Directory) {
          if (await _tryRenameDirectory(fromPath, toPath, label: '应用 $name')) {
            anyOk = true;
            continue;
          }
          _logger.info('Migration053: 应用 $name rename 失败，改为复制');
          final copied = await _copyTree(fromPath, toPath);
          if (copied.ok) {
            anyOk = true;
            partialSkip = partialSkip || copied.partialSkip;
          } else {
            partialSkip = true;
            _logger.warning('Migration053: 应用复制失败，保留原路径: $fromPath');
          }
        } else if (entity is File) {
          try {
            await File(_fsPath(fromPath)).rename(_fsPath(toPath));
            anyOk = true;
          } catch (_) {
            try {
              await File(_fsPath(fromPath)).copy(_fsPath(toPath));
              anyOk = true;
            } catch (e) {
              partialSkip = true;
              _logger.warning('Migration053: 应用目录文件跳过 $fromPath: $e');
            }
          }
        }
      } catch (e) {
        partialSkip = true;
        _logger.warning('Migration053: 沙盒项跳过 ${entity.path}: $e');
      }
    }

    if (!hadMatch) {
      return (ok: true, partialSkip: false);
    }
    if (await _isDirectoryEmpty(legacyContainer)) {
      await _deleteIfExists(Directory(_fsPath(legacyContainer)));
    }
    return (ok: anyOk, partialSkip: partialSkip);
  }

  static Future<List<FileSystemEntity>> _listDirectChildren(String dirPath) async {
    if (!await _directoryExists(dirPath)) return const [];
    final dir = await _resolveDirectory(dirPath);
    if (dir == null) return const [];
    try {
      return await dir.list(followLinks: false).toList();
    } catch (e) {
      _logger.warning('Migration053: 无法列举顶层目录 $dirPath: $e');
      return const [];
    }
  }

  static Future<({bool ok, bool partialSkip})> _copyTree(
    String src,
    String dest,
  ) async {
    if (Platform.isWindows) {
      return _windowsRobocopyCopy(src, dest);
    }
    if (Platform.isMacOS) {
      final cloned = await _macosCloneTree(src, dest);
      if (cloned.ok) return cloned;
    }
    return _dartCopyTree(src, dest);
  }

  /// APFS clonefile：同盘大文件几乎瞬时，失败再回退 Dart 复制
  static Future<({bool ok, bool partialSkip})> _macosCloneTree(
    String src,
    String dest,
  ) async {
    try {
      await Directory(dest).create(recursive: true);
      final result = await Process.run('cp', ['-acR', '$src/.', dest]);
      if (result.exitCode == 0 && await _directoryExists(dest)) {
        _logger.info('Migration053: cp -c clone $src → $dest');
        // clone 成功也不保证每个文件都到了（占用文件可能被跳过），走 prune 而不是整棵删源
        return (ok: true, partialSkip: true);
      }
      _logger.warning(
        'Migration053: cp -c 失败 exit=${result.exitCode} '
        '${result.stderr.toString().trim()}',
      );
      return (ok: false, partialSkip: false);
    } catch (e) {
      _logger.warning('Migration053: cp -c 执行失败: $e');
      return (ok: false, partialSkip: false);
    }
  }

  /// 对照 [dest]，从 [legacy] 删除已成功拷贝的文件/空目录，只留下未拷贝成功的内容。
  ///
  /// 文件以「目标存在且大小一致」视为拷贝成功；目录在子项裁剪后若为空则删除。
  /// 源删除失败视为垃圾残留，不阻断迁移。
  ///
  /// `bundled_apps` / `installed_apps` 下每个应用目录视为整体：只要该应用有任一
  /// 文件未拷成功，就整份保留在原路径，并从 `apps.json` 注销。
  /// 应用已完整拷到新根时，即使源目录删不掉也不从 `apps.json` 移除。
  static Future<void> pruneLegacyKeepingUncopied({
    required String legacy,
    required String dest,
  }) async {
    if (!await _directoryExists(legacy)) return;

    final failedSandboxApps = <String>{};
    await _pruneLegacyKeepingUncopiedRecursive(
      legacyDir: legacy,
      destDir: dest,
      destRoot: dest,
      failedSandboxApps: failedSandboxApps,
    );

    if (failedSandboxApps.isNotEmpty) {
      await _stripFailedAppsFromAppsJson(dest, failedSandboxApps);
    }

    if (await _isDirectoryEmpty(legacy)) {
      await _deleteLegacyRootBestEffort(legacy);
      return;
    }
    _logger.warning(
      'Migration053: 已清理成功拷贝项，legacy 仅保留未拷贝内容: $legacy',
    );
  }

  static bool _isSandboxAppContainerName(String name) {
    return name == SupportLayout.legacyBundledAppsDirName ||
        name == SupportLayout.legacyInstalledAppsDirName ||
        name == SupportLayout.appDirName ||
        name == SupportLayout.iappDirName;
  }

  /// 旧根 `bundled_apps`/`installed_apps` 在新根可能已改名为 `app`/`iapp`
  static Future<String> _resolveDestCounterpart({
    required String destParent,
    required String legacyName,
  }) async {
    final sameName = path.join(destParent, legacyName);
    if (await _directoryExists(sameName) || await _fileExists(sameName)) {
      return sameName;
    }
    final renamed = switch (legacyName) {
      SupportLayout.legacyBundledAppsDirName => SupportLayout.appDirName,
      SupportLayout.legacyInstalledAppsDirName => SupportLayout.iappDirName,
      SupportLayout.appDirName => SupportLayout.legacyBundledAppsDirName,
      SupportLayout.iappDirName => SupportLayout.legacyInstalledAppsDirName,
      _ => null,
    };
    if (renamed != null) {
      final mapped = path.join(destParent, renamed);
      if (await _directoryExists(mapped) || await _fileExists(mapped)) {
        return mapped;
      }
    }
    return sameName;
  }

  static Future<void> _pruneLegacyKeepingUncopiedRecursive({
    required String legacyDir,
    required String destDir,
    required String destRoot,
    required Set<String> failedSandboxApps,
  }) async {
    if (!await _directoryExists(legacyDir)) return;
    final source = await _resolveDirectory(legacyDir);
    if (source == null) return;

    final entities = <FileSystemEntity>[];
    try {
      await for (final entity in source.list(followLinks: false)) {
        entities.add(entity);
      }
    } catch (e) {
      // 无法列举则整目录保留（可能正是当初拷贝失败的那棵子树）
      _logger.warning(
        'Migration053: 无法列举 legacy 子树，整目录保留: $legacyDir ($e)',
      );
      return;
    }

    final inAppContainer = _isSandboxAppContainerName(
      path.basename(_stripLongPrefix(legacyDir)),
    );

    for (final entity in entities) {
      final name = path.basename(_stripLongPrefix(entity.path));
      if (name == '.' || name == '..') continue;
      final legacyChild = path.join(legacyDir, name);
      final destChild = await _resolveDestCounterpart(
        destParent: destDir,
        legacyName: name,
      );

      if (entity is Directory) {
        if (inAppContainer) {
          // 沙盒应用目录：任一文件未迁成功则整份应用留在原路径
          if (await _treeFullyCopied(legacyChild, destChild)) {
            await _deleteIfExists(Directory(_fsPath(legacyChild)));
          } else {
            failedSandboxApps.add(name);
            // 新根里的残缺副本不能再当已安装应用用，避免启动时被 apps.json / 目录扫描加回来
            await _deleteIfExists(Directory(_fsPath(destChild)));
            _logger.warning(
              'Migration053: 应用未完整拷贝，整份保留原路径并从新根注销: $legacyChild',
            );
          }
          continue;
        }
        if (await _directoryExists(destChild)) {
          await _pruneLegacyKeepingUncopiedRecursive(
            legacyDir: legacyChild,
            destDir: destChild,
            destRoot: destRoot,
            failedSandboxApps: failedSandboxApps,
          );
          if (await _isDirectoryEmpty(legacyChild)) {
            await _deleteIfExists(Directory(_fsPath(legacyChild)));
          }
        }
        // dest 无此目录 → 整棵子树都未拷成功，原样保留
      } else if (entity is File) {
        if (await _destFileMatchesSource(
          sourcePath: legacyChild,
          destPath: destChild,
        )) {
          try {
            await File(_fsPath(legacyChild)).delete();
          } catch (e) {
            _logger.warning(
              'Migration053: 源文件删除失败，保留为垃圾文件: $legacyChild ($e)',
            );
          }
        }
      }
    }
  }

  /// 未迁入新根的沙盒应用从 `apps.json` 注销，启动后不再出现在已安装列表
  static Future<void> _stripFailedAppsFromAppsJson(
    String destRoot,
    Set<String> failedFolders,
  ) async {
    if (failedFolders.isEmpty) return;
    final candidates = [
      path.join(destRoot, SupportLayout.iappDirName, 'apps.json'),
      path.join(
        destRoot,
        SupportLayout.legacyInstalledAppsDirName,
        'apps.json',
      ),
    ];
    for (final jsonPath in candidates) {
      if (!await _fileExists(jsonPath)) continue;
      final file = File(_fsPath(jsonPath));
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map<String, dynamic>) continue;
        final apps = decoded['apps'];
        if (apps is! List) continue;

        final kept = <dynamic>[];
        var removed = 0;
        for (final raw in apps) {
          if (raw is Map && _appsJsonEntryMatchesFailed(raw, failedFolders)) {
            removed++;
            continue;
          }
          kept.add(raw);
        }
        if (removed == 0) continue;

        decoded['apps'] = kept;
        await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(decoded),
        );
        _logger.warning(
          'Migration053: 已从 apps.json 移除 $removed 个未迁成功的应用: $jsonPath'
          ' folders=$failedFolders',
        );
      } catch (e) {
        _logger.warning('Migration053: 更新 apps.json 失败 $jsonPath: $e');
      }
    }
  }

  static bool _appsJsonEntryMatchesFailed(
    Map<dynamic, dynamic> entry,
    Set<String> failedFolders,
  ) {
    final id = entry['id']?.toString();
    final folder = entry['folder']?.toString();
    if (id != null && failedFolders.contains(id)) return true;
    if (folder != null && failedFolders.contains(folder)) return true;
    final external = entry['externalPath']?.toString();
    if (external == null || external.isEmpty) return false;
    final normalized = path.normalize(external);
    final parts = path.split(normalized);
    return parts.any(failedFolders.contains);
  }

  /// [srcDir] 中每个文件都已出现在 [destDir] 且大小一致
  static Future<bool> _treeFullyCopied(String srcDir, String destDir) async {
    if (!await _directoryExists(srcDir)) return true;
    if (!await _directoryExists(destDir)) return false;
    final source = await _resolveDirectory(srcDir);
    if (source == null) return true;

    try {
      await for (final entity in source.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final rel = path.relative(
          _stripLongPrefix(entity.path),
          from: _stripLongPrefix(srcDir),
        );
        final destFile = path.join(destDir, rel);
        if (!await _destFileMatchesSource(
          sourcePath: _stripLongPrefix(entity.path),
          destPath: destFile,
        )) {
          return false;
        }
      }
    } catch (e) {
      _logger.warning(
        'Migration053: 无法校验应用树完整性，整份保留: $srcDir ($e)',
      );
      return false;
    }
    return true;
  }

  static Future<bool> _destFileMatchesSource({
    required String sourcePath,
    required String destPath,
  }) async {
    if (!await _fileExists(destPath)) return false;
    final dest = File(_fsPath(destPath));
    try {
      final srcLen = await File(_fsPath(sourcePath)).length();
      final destLen = await dest.length();
      return srcLen == destLen;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _tryRenameDirectory(
    String from,
    String to, {
    required String label,
  }) async {
    Object? lastError;
    final attempts = Platform.isWindows
        ? <(String, String)>[(from, to), (_fsPath(from), _fsPath(to))]
        : <(String, String)>[(from, to)];
    for (final (src, dst) in attempts) {
      try {
        await Directory(src).rename(dst);
        _logger.info('Migration053: $label rename 成功 $from → $to');
        return true;
      } catch (e) {
        lastError = e;
      }
    }
    _logger.warning('Migration053: $label rename 失败: $lastError');
    return false;
  }

  /// Windows：先复制再尽力删源。源删除失败视为垃圾残留，不让迁移失败。
  static Future<({bool ok, bool partialSkip})> _windowsRobocopyMove(
    String src,
    String dest,
  ) async {
    final copied = await _windowsRobocopyCopy(src, dest);
    if (copied.ok && !copied.partialSkip) {
      await _deleteLegacyRootBestEffort(src);
    }
    return copied;
  }

  /// Windows robocopy /E：只复制不删源（用于 staging；扛长路径 / 异常文件名）
  ///
  /// 个别文件拷贝失败（占用、非法名等）不视为整树失败：robocopy 退出码
  /// bit3(=8) 表示「部分失败」，只要未出现严重错误(16)且目标已生成即成功。
  static Future<({bool ok, bool partialSkip})> _windowsRobocopyCopy(
    String src,
    String dest,
  ) async {
    return _windowsRobocopy(src, dest, move: false);
  }

  static Future<({bool ok, bool partialSkip})> _windowsRobocopy(
    String src,
    String dest, {
    required bool move,
  }) async {
    try {
      await Directory(path.dirname(dest)).create(recursive: true);
      final args = <String>[
        src,
        dest,
        '/E',
        if (move) '/MOVE',
        if (!move) '/MT:8',
        '/COPY:DAT',
        '/R:1',
        '/W:1',
        '/XJ',
        '/NFL',
        '/NDL',
        '/NJH',
        '/NJS',
        '/NP',
      ];
      final result = await Process.run('robocopy', args);
      final code = result.exitCode;
      // 0–7：正常；8–15：部分文件失败但仍继续；16+：严重错误
      final fatal = code >= 16 || code < 0;
      final partialSkip = (code & 8) != 0;
      _logger.info(
        'Migration053: robocopy${move ? " /MOVE" : " /E"} $src → $dest '
        'exit=$code stderr=${result.stderr.toString().trim()}',
      );
      if (fatal) {
        _logger.warning('Migration053: robocopy 严重失败 exit=$code');
        return (ok: false, partialSkip: false);
      }
      if (partialSkip) {
        _logger.warning(
          'Migration053: robocopy 部分文件跳过/失败（已继续）exit=$code',
        );
      }
      if (move && !partialSkip) {
        await _deleteLegacyRootBestEffort(src);
      } else if (move && partialSkip) {
        _logger.warning(
          'Migration053: robocopy /MOVE 有跳过文件，保留源目录: $src',
        );
      }
      final exists = await _directoryExists(dest);
      return (ok: exists, partialSkip: partialSkip);
    } catch (e) {
      _logger.warning('Migration053: robocopy 执行失败: $e');
      return (ok: false, partialSkip: false);
    }
  }

  static Future<({bool ok, bool partialSkip})> _dartCopyTree(
    String src,
    String dest,
  ) async {
    try {
      final skipped = await _copyDirectoryRecursive(
        Directory(_fsPath(src)),
        Directory(_fsPath(dest)),
      );
      final exists = await _directoryExists(dest);
      return (ok: exists, partialSkip: skipped);
    } catch (e) {
      _logger.warning('Migration053: Dart 复制失败: $e');
      final exists = await _directoryExists(dest) ||
          await SupportLayout.hasMeaningfulData(dest);
      return (ok: exists, partialSkip: true);
    }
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
    if (!await _directoryExists(dirPath)) return true;
    final dir = await _resolveDirectory(dirPath);
    if (dir == null) return true;
    try {
      await for (final _ in dir.list(followLinks: false)) {
        return false;
      }
    } catch (e) {
      _logger.warning('Migration053: 无法判断目录是否为空 $dirPath: $e');
      // 无法列举时保守视为非空，避免误删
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
      _logger.warning(
        'Migration053: 删除失败，保留为垃圾文件，不影响迁移: ${entity.path} ($e)',
      );
    }
  }

  /// 数据根路径若被同名文件占用，先移除以便创建目录
  static Future<void> _ensureDirectoryPath(String dirPath) async {
    try {
      if (await File(dirPath).exists()) {
        await File(dirPath).delete();
      }
    } catch (e) {
      _logger.warning(
        'Migration053: 无法移除占用目录路径的文件: $dirPath ($e)',
      );
    }
  }

  /// Windows 扩展长度路径前缀，避免深目录（如 Python site-packages）PathNotFound
  static String _fsPath(String p) {
    if (!Platform.isWindows) return p;
    final normalized = path.normalize(p).replaceAll('/', '\\');
    const longPrefix = '\\?\\';
    const uncPrefix = '\\?\\UNC\\';
    if (normalized.startsWith(longPrefix)) return normalized;
    if (normalized.startsWith('\\\\')) {
      return uncPrefix + normalized.substring(2);
    }
    return longPrefix + normalized;
  }

  static String _stripLongPrefix(String p) {
    const longPrefix = '\\?\\';
    const uncPrefix = '\\?\\UNC\\';
    if (p.startsWith(uncPrefix)) return '\\\\${p.substring(uncPrefix.length)}';
    if (p.startsWith(longPrefix)) return p.substring(longPrefix.length);
    return p;
  }

  /// Windows 长路径下 [Directory.exists] / [File.exists] 可能抛错而非返回 false
  static Iterable<String> _pathCandidates(String p) sync* {
    yield p;
    if (Platform.isWindows) {
      final long = _fsPath(p);
      if (long != p) yield long;
    }
  }

  static Future<bool> _directoryExists(String p) async {
    return await _resolveDirectory(p) != null;
  }

  static Future<Directory?> _resolveDirectory(String p) async {
    for (final candidate in _pathCandidates(p)) {
      try {
        final dir = Directory(candidate);
        if (await dir.exists()) return dir;
      } catch (_) {}
    }
    return null;
  }

  static Future<bool> _fileExists(String p) async {
    for (final candidate in _pathCandidates(p)) {
      try {
        if (await File(candidate).exists()) return true;
      } catch (_) {}
    }
    return false;
  }

  static Future<void> _deleteLegacyRootBestEffort(String legacyDir) async {
    if (!await _directoryExists(legacyDir)) return;
    final source = await _resolveDirectory(legacyDir);
    if (source == null) return;
    try {
      await source.delete(recursive: true);
      _logger.info('已删除 legacy 目录: $legacyDir');
    } catch (e) {
      // 句柄未释放时删不掉很常见；数据已在新根，不应让导入失败
      _logger.warning(
        'Migration053: 源目录删除失败，保留为垃圾目录，不影响迁移: $legacyDir ($e)',
      );
    }
  }

  /// 旧 cache 根及其空父目录删到 [stopAt] 为止（Windows 顺带清掉 Company 层）
  static Future<void> _deleteEmptyCacheAncestors(
    String legacyCacheRoot, {
    required String stopAt,
  }) async {
    var current = path.normalize(legacyCacheRoot);
    final stop = path.normalize(stopAt);
    while (current.isNotEmpty && !path.equals(current, stop)) {
      if (!await _isDirectoryEmpty(current)) return;
      await _deleteIfExists(Directory(current));
      current = path.normalize(path.dirname(current));
    }
  }

  /// 只拷目标尚不存在的文件，不覆盖（避免冲掉已打开的当天日志）
  static Future<void> _copyMissingTree(String source, String dest) async {
    if (!await _directoryExists(source)) return;
    final srcRoot = await _resolveDirectory(source);
    if (srcRoot == null) return;
    await Directory(_fsPath(dest)).create(recursive: true);

    try {
      await for (final entity in srcRoot.list(followLinks: false)) {
        final name = path.basename(_stripLongPrefix(entity.path));
        if (name == '.' || name == '..') continue;
        final fromPath = path.join(source, name);
        final toPath = path.join(dest, name);
        if (entity is Directory) {
          await _copyMissingTree(fromPath, toPath);
        } else if (entity is File) {
          if (await _fileExists(toPath)) continue;
          try {
            await File(_fsPath(fromPath)).copy(_fsPath(toPath));
          } catch (e) {
            _logger.warning('Migration053: 拷贝 cache 失败 $fromPath: $e');
          }
        }
      }
    } catch (e) {
      _logger.warning('Migration053: 列举 cache 目录失败 $source: $e');
    }
  }

  static Future<bool> _copyDirectoryRecursive(
    Directory source,
    Directory destination,
  ) async {
    final srcRoot = _stripLongPrefix(source.path);
    final dstRoot = _stripLongPrefix(destination.path);
    await Directory(_fsPath(dstRoot)).create(recursive: true);
    var skipped = false;

    Stream<FileSystemEntity> listing;
    try {
      listing = Directory(_fsPath(srcRoot)).list(followLinks: false);
    } on PathNotFoundException catch (e) {
      _logger.warning(
        'Migration053: 无法列举目录，尝试 robocopy 后跳过: $srcRoot ($e)',
      );
      if (Platform.isWindows) {
        final r = await _windowsRobocopyCopy(srcRoot, dstRoot);
        return !r.ok || r.partialSkip;
      }
      return true;
    } catch (e) {
      _logger.warning('Migration053: 列举目录失败，跳过: $srcRoot ($e)');
      return true;
    }

    await for (final entity in listing) {
      final name = path.basename(_stripLongPrefix(entity.path));
      final newPath = path.join(dstRoot, name);
      try {
        if (entity is Directory) {
          final childSkipped = await _copyDirectoryRecursive(
            Directory(entity.path),
            Directory(newPath),
          );
          skipped = skipped || childSkipped;
        } else if (entity is File) {
          await File(_fsPath(_stripLongPrefix(entity.path)))
              .copy(_fsPath(newPath));
        }
      } catch (e) {
        skipped = true;
        _logger.warning(
          'Migration053: 跳过无法复制的项 ${entity.path} → $newPath ($e)',
        );
      }
    }
    return skipped;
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
    if (!await _directoryExists(fromPath)) return;
    final from = await _resolveDirectory(fromPath);
    if (from == null) return;

    if (await _directoryExists(toPath)) {
      var hasChild = false;
      try {
        final to = await _resolveDirectory(toPath);
        if (to != null) {
          await for (final _ in to.list(followLinks: false)) {
            hasChild = true;
            break;
          }
        }
      } catch (e) {
        _logger.warning('Migration053: 无法列举就地改名目标 $toPath: $e');
        hasChild = true;
      }
      if (hasChild) {
        _logger.warning('Migration053: 就地改名目标非空，合并进目标而不覆盖: $toPath');
        await _mergeMissingFrom(source: fromPath, dest: toPath);
        await _deleteIfExists(from);
        return;
      }
      await _deleteIfExists(Directory(toPath));
    }

    try {
      await from.rename(toPath);
      _logger.info('就地改名: $fromPath → $toPath');
    } catch (e) {
      _logger.warning('就地 rename 失败，改为复制: $e');
      try {
        if (Platform.isWindows) {
          final moved = await _windowsRobocopyMove(fromPath, toPath);
          if (moved.ok) return;
        }
        await _copyDirectoryRecursive(from, Directory(toPath));
        try {
          await from.delete(recursive: true);
        } catch (delErr) {
          _logger.warning(
            'Migration053: 源目录删除失败，保留为垃圾目录，不影响迁移: $delErr',
          );
        }
      } catch (copyErr) {
        _logger.warning(
          'Migration053: 就地改名复制失败，跳过: $fromPath → $toPath ($copyErr)',
        );
      }
    }
  }

  Future<void> _rewriteJsonAbsolutePaths(String dataDir) async {
    final legacies = await _collectLegacyPrefixes(dataDir);

    final appsJson = File(path.join(SupportLayout.iappDir(dataDir), 'apps.json'));
    if (await _fileExists(appsJson.path)) {
      await _rewriteJsonFile(appsJson, dataDir, legacies);
    }

    // 兼容尚未改名的旧路径
    final legacyAppsJson = File(
      path.join(dataDir, SupportLayout.legacyInstalledAppsDirName, 'apps.json'),
    );
    if (await _fileExists(legacyAppsJson.path)) {
      await _rewriteJsonFile(legacyAppsJson, dataDir, legacies);
    }

    for (final rootName in [
      SupportLayout.appDirName,
      SupportLayout.iappDirName,
      SupportLayout.legacyBundledAppsDirName,
      SupportLayout.legacyInstalledAppsDirName,
    ]) {
      final rootPath = path.join(dataDir, rootName);
      if (!await _directoryExists(rootPath)) continue;
      final root = await _resolveDirectory(rootPath);
      if (root == null) continue;
      try {
        await for (final entity
            in root.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          if (path.basename(entity.path) != 'app.json') continue;
          await _rewriteJsonFile(entity, dataDir, legacies);
        }
      } catch (e) {
        _logger.warning('Migration053: 扫描 app.json 跳过 $rootPath: $e');
      }
    }

    final downloadStates = File(
      path.join(dataDir, 'models', '.download_states.json'),
    );
    if (await _fileExists(downloadStates.path)) {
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
          path.join(
            appData,
            SupportLayout.legacyWindowsCompanyFolder,
            SupportLayout.legacyWindowsProductFolder,
          ),
        );
      }
    } else {
      result.add(
        path.join(parent, SupportLayout.legacyMacosBundleFolder),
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
