import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../../host/runtime_host.dart';
import '../../storage/hive_storage.dart';
import '../migration.dart';
import '../support_layout.dart';
import '../sandbox_app_process_killer.dart';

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
    // 就地改名 app/iapp 前也需释放文件锁
    await SandboxAppProcessKiller.closeProcessesUnderRoots([appSupportPath]);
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
  /// 幂等：无 legacy 时跳过。
  ///
  /// **数据安全原则**：
  /// - 中途失败不得销毁「唯一副本」（禁止先 MOVE 再失败后删目标重试）
  /// - 重试前若新旧根都有数据，先把目标侧独有内容救回 legacy，再清理半成品
  /// - 非原子路径只用 copy→校验→再删源；整树 rename 同卷瞬时且原子，可直接用
  static Future<void> importLegacyIfNeeded({
    required String dataDir,
    required List<String> legacyDataDirs,
  }) async {
    final marker = File(_importMarkerPath(dataDir));
    final stagingPath = _importStagingPath(dataDir);

    final legacyPeek = await _findLegacySource(dataDir, legacyDataDirs);

    // 未完成导入 / 双根并存：先救回目标侧独有数据，再清理半成品重试
    final needsRescueCleanup = await marker.exists() ||
        (legacyPeek != null && await SupportLayout.hasMeaningfulData(dataDir));
    if (needsRescueCleanup) {
      _logger.warning(
        'Migration053: 检测到未完成导入，先救回半成品再重试: dataDir=$dataDir',
      );
      if (legacyPeek != null) {
        await SandboxAppProcessKiller.closeProcessesUnderRoots([
          dataDir,
          legacyPeek,
        ]);
        await _rescuePartialImportToLegacy(
          dataDir: dataDir,
          legacy: legacyPeek,
        );
      }
      await _deleteIfExists(Directory(dataDir));
      await _deleteIfExists(Directory(stagingPath));
      try {
        if (await marker.exists()) await marker.delete();
      } catch (_) {}
    }

    final legacy = await _findLegacySource(dataDir, legacyDataDirs);
    if (legacy == null) {
      _logger.info('Migration053: 无需从 legacy 导入');
      return;
    }

    await SandboxAppProcessKiller.closeProcessesUnderRoots([
      dataDir,
      legacy,
      ...legacyDataDirs,
    ]);

    if (await Directory(dataDir).exists()) {
      if (!await _isDirectoryEmpty(dataDir)) {
        await _rescuePartialImportToLegacy(dataDir: dataDir, legacy: legacy);
        await _deleteIfExists(Directory(dataDir));
      } else {
        await Directory(dataDir).delete(recursive: true);
      }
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

  /// 把 dataDir 中 legacy 缺少的顶层项救回，避免重试删目标时丢唯一副本
  static Future<void> _rescuePartialImportToLegacy({
    required String dataDir,
    required String legacy,
  }) async {
    final srcRoot = Directory(_fsPath(dataDir));
    if (!await srcRoot.exists()) return;
    await Directory(legacy).create(recursive: true);

    await for (final entity in srcRoot.list(followLinks: false)) {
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
        if (!await Directory(toPath).exists()) {
          _logger.info('Migration053: 救回目录 $fromPath → $toPath');
          try {
            await Directory(_fsPath(fromPath)).rename(_fsPath(toPath));
          } catch (_) {
            final result = Platform.isWindows
                ? await _windowsRobocopyCopy(fromPath, toPath)
                : await _dartCopyTree(fromPath, toPath);
            if (result.ok) {
              await _deleteLegacyRootBestEffort(fromPath);
            } else {
              _logger.severe('Migration053: 无法救回目录 $fromPath');
            }
          }
        } else {
          _logger.info('Migration053: 合并半成品目录 $fromPath → $toPath');
          if (Platform.isWindows) {
            await _windowsRobocopyCopy(fromPath, toPath);
          } else {
            await _dartCopyTree(fromPath, toPath);
          }
        }
      } else if (entity is File) {
        if (!await File(toPath).exists()) {
          _logger.info('Migration053: 救回文件 $fromPath → $toPath');
          try {
            await File(_fsPath(fromPath)).rename(_fsPath(toPath));
          } catch (_) {
            try {
              await File(_fsPath(fromPath)).copy(_fsPath(toPath));
            } catch (e) {
              _logger.severe('Migration053: 无法救回文件 $fromPath: $e');
            }
          }
        }
      }
    }
  }

  /// 导入策略：整树 rename → copy 到 staging → 晋升 → 成功后再删源
  static Future<void> _importLegacyTree({
    required String legacy,
    required String dataDir,
  }) async {
    final stagingPath = _importStagingPath(dataDir);

    /// [hadPartialSkip] 时只清掉已成功落在 [dataDir] 的项，legacy 仅留未拷贝内容
    Future<void> finalizeSuccess({required bool hadPartialSkip}) async {
      await SandboxAppProcessKiller.closeProcessesUnderRoots([legacy]);
      if (hadPartialSkip) {
        await pruneLegacyKeepingUncopied(legacy: legacy, dest: dataDir);
      } else {
        await _deleteLegacyRootBestEffort(legacy);
      }
    }

    if (await _tryRenameDirectory(legacy, dataDir, label: '整树')) {
      return;
    }
    await SandboxAppProcessKiller.closeProcessesUnderRoots([legacy, dataDir]);
    await Future.delayed(const Duration(milliseconds: 1200));
    if (await _tryRenameDirectory(legacy, dataDir, label: '整树重试')) {
      return;
    }

    await _deleteIfExists(Directory(stagingPath));
    await _deleteIfExists(Directory(dataDir));

    final copyResult = Platform.isWindows
        ? await _windowsRobocopyCopy(legacy, stagingPath)
        : await _dartCopyTree(legacy, stagingPath);
    if (!copyResult.ok) {
      throw StateError(
        'Migration053: 无法复制到 staging（请关闭占用文件的应用后重试）: $stagingPath',
      );
    }
    var hadPartialSkip = copyResult.partialSkip;

    if (await _tryRenameDirectory(stagingPath, dataDir, label: 'staging 晋升')) {
      await finalizeSuccess(hadPartialSkip: hadPartialSkip);
      return;
    }

    final promoteResult = Platform.isWindows
        ? await _windowsRobocopyCopy(stagingPath, dataDir)
        : await _dartCopyTree(stagingPath, dataDir);
    if (!promoteResult.ok) {
      throw StateError('Migration053: staging 无法晋升到 $dataDir');
    }
    hadPartialSkip = hadPartialSkip || promoteResult.partialSkip;

    await _deleteIfExists(Directory(stagingPath));
    await finalizeSuccess(hadPartialSkip: hadPartialSkip);
  }

  /// 对照 [dest]，从 [legacy] 删除已成功拷贝的文件/空目录，只留下未拷贝成功的内容。
  ///
  /// 文件以「目标存在且大小一致」视为拷贝成功；目录在子项裁剪后若为空则删除。
  static Future<void> pruneLegacyKeepingUncopied({
    required String legacy,
    required String dest,
  }) async {
    final legacyRoot = Directory(_fsPath(legacy));
    if (!await legacyRoot.exists()) return;

    await _pruneLegacyKeepingUncopiedRecursive(
      legacyDir: legacy,
      destDir: dest,
    );

    if (await _isDirectoryEmpty(legacy)) {
      await _deleteLegacyRootBestEffort(legacy);
      return;
    }
    _logger.warning(
      'Migration053: 已清理成功拷贝项，legacy 仅保留未拷贝内容: $legacy',
    );
  }

  static Future<void> _pruneLegacyKeepingUncopiedRecursive({
    required String legacyDir,
    required String destDir,
  }) async {
    final source = Directory(_fsPath(legacyDir));
    if (!await source.exists()) return;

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

    for (final entity in entities) {
      final name = path.basename(_stripLongPrefix(entity.path));
      if (name == '.' || name == '..') continue;
      final legacyChild = path.join(legacyDir, name);
      final destChild = path.join(destDir, name);

      if (entity is Directory) {
        if (await Directory(_fsPath(destChild)).exists()) {
          await _pruneLegacyKeepingUncopiedRecursive(
            legacyDir: legacyChild,
            destDir: destChild,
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
              'Migration053: 清理已拷贝 legacy 文件失败 $legacyChild: $e',
            );
          }
        }
      }
    }
  }

  static Future<bool> _destFileMatchesSource({
    required String sourcePath,
    required String destPath,
  }) async {
    final dest = File(_fsPath(destPath));
    if (!await dest.exists()) return false;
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
    try {
      await Directory(from).rename(to);
      _logger.info('Migration053: $label rename 成功 $from → $to');
      return true;
    } catch (e) {
      _logger.warning('Migration053: $label rename 失败: $e');
      return false;
    }
  }

  /// Windows robocopy /MOVE：把 [src] 整树搬到 [dest]
  static Future<({bool ok, bool partialSkip})> _windowsRobocopyMove(
    String src,
    String dest,
  ) async {
    return _windowsRobocopy(src, dest, move: true);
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
      final exists = await Directory(dest).exists();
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
      final exists = await Directory(dest).exists();
      return (ok: exists, partialSkip: skipped);
    } catch (e) {
      _logger.warning('Migration053: Dart 复制失败: $e');
      final exists = await Directory(dest).exists() ||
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

  static Future<void> _deleteLegacyRootBestEffort(String legacyDir) async {
    final source = Directory(_fsPath(legacyDir));
    if (!await source.exists()) return;
    try {
      await source.delete(recursive: true);
      _logger.info('已删除 legacy 目录: $legacyDir');
    } catch (e) {
      // 句柄未释放时删不掉很常见；数据已在新根，不应让导入失败
      _logger.warning(
        'Migration053: legacy 目录未能完全删除（可稍后手动删）: $legacyDir ($e)',
      );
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
    final from = Directory(fromPath);
    if (!await from.exists()) return;

    final to = Directory(toPath);
    if (await to.exists()) {
      var hasChild = false;
      await for (final _ in to.list(followLinks: false)) {
        hasChild = true;
        break;
      }
      if (hasChild) {
        _logger.warning('Migration053: 就地改名目标非空，清理后重试: $toPath');
        await _deleteIfExists(to);
      } else {
        await to.delete();
      }
    }

    try {
      await from.rename(toPath);
      _logger.info('就地改名: $fromPath → $toPath');
    } catch (e) {
      _logger.warning('就地 rename 失败，改为复制: $e');
      if (Platform.isWindows) {
        final moved = await _windowsRobocopyMove(fromPath, toPath);
        if (moved.ok) return;
      }
      await _copyDirectoryRecursive(from, to);
      try {
        await from.delete(recursive: true);
      } catch (delErr) {
        _logger.warning('就地改名后清理源目录失败（可忽略）: $delErr');
      }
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
