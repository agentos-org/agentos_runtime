import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../logging/app_logger.dart';
import 'migration.dart';
import 'migrations/migration_0_5_3.dart';
import 'support_layout.dart';

/// Migration execution engine
///
/// Responsible for running data migrations in version order and persisting migration progress.
/// Migration records are stored in `migration_state.json` under the data root.
class MigrationRunner {
  static final Logger _logger = AppLogger.migration;
  static const String _stateFileName = SupportLayout.migrationStateFileName;

  final String _appSupportPath;
  final List<String> _legacyDataDirs;
  final List<Migration> _migrations;

  MigrationRunner({
    required String appSupportPath,
    required List<Migration> migrations,
    List<String> legacyDataDirs = const [],
  })  : _appSupportPath = appSupportPath,
        _legacyDataDirs = List.of(legacyDataDirs),
        _migrations = List.of(migrations)..sort();

  /// Run all pending migrations
  ///
  /// [ensureHive] is called before the first [Migration.requiresHive] migration (or after all are done),
  /// to guarantee that the root-switch import happens before Hive is opened.
  ///
  /// Returns the number of migrations actually executed.
  Future<int> run({required Future<void> Function() ensureHive}) async {
    // Once the new root records >= 0.5.3, no more top-up copying/pruning of the old root is done. The root-switch import must run
    // while 0.5.3 is "not yet completed" and before creating an empty dataDir / Hive.init, otherwise on Windows the same-volume
    // whole-tree rename would be blocked by a pre-created empty directory.
    final recordedVersion = await _readCurrentVersion();
    final skipLegacyImport = recordedVersion != null &&
        Migration.compareVersions(recordedVersion, '0.5.3') >= 0;
    if (skipLegacyImport) {
      _logger.info('数据版本 $recordedVersion，跳过旧根换根导入');
    } else {
      await Migration053.importLegacyIfNeeded(
        dataDir: _appSupportPath,
        legacyDataDirs: _legacyDataDirs,
      );
    }

    await Directory(_appSupportPath).create(recursive: true);

    final currentVersion = await _readCurrentVersion();
    _logger.info('当前数据版本: ${currentVersion ?? "首次运行"}');

    final pending = _pendingMigrations(currentVersion);
    if (pending.isEmpty) {
      _logger.info('无需迁移');
      await ensureHive();
      return 0;
    }

    _logger.info('待执行迁移: ${pending.length} 项');

    var hiveReady = false;
    final executed = <Migration>[];
    var executedCount = 0;

    for (final migration in pending) {
      if (migration.requiresHive && !hiveReady) {
        await ensureHive();
        hiveReady = true;
      }

      _logger.info('执行迁移 → ${migration.version}: ${migration.description}');
      try {
        await migration.migrate(_appSupportPath);
        await _writeCurrentVersion(migration.version);
        executed.add(migration);
        executedCount++;
        _logger.info('迁移 ${migration.version} 完成');
      } catch (e, st) {
        _logger.severe('迁移 ${migration.version} 失败', e, st);
        if (migration.version == '0.5.3') {
          await _writeCurrentVersion(migration.version);
          _logger.warning('Migration053: 仍将 0.5.3 标记为完成，并以新根继续启动');
        }
        // Abort after a migration fails, to avoid skipping later migrations that depend on it
        break;
      }
    }

    if (!hiveReady) {
      await ensureHive();
      hiveReady = true;
    }

    for (final migration in executed) {
      try {
        await migration.migrateAfterHive(_appSupportPath);
      } catch (e, st) {
        _logger.severe(
          '迁移 ${migration.version} migrateAfterHive 失败',
          e,
          st,
        );
        break;
      }
    }

    return executedCount;
  }

  /// Select the migrations that need to run (version > currentVersion)
  List<Migration> _pendingMigrations(String? currentVersion) {
    if (currentVersion == null) return List.of(_migrations);
    return _migrations
        .where((m) => Migration.compareVersions(m.version, currentVersion) > 0)
        .toList();
  }

  /// Read the current data version
  Future<String?> _readCurrentVersion() async {
    try {
      final file = File(path.join(_appSupportPath, _stateFileName));
      if (!await file.exists()) return null;

      final content = await file.readAsString();
      final json = jsonDecode(content) as Map<String, dynamic>;
      return json['version'] as String?;
    } catch (e) {
      _logger.warning('读取迁移状态失败: $e');
      return null;
    }
  }

  /// Write the current data version
  Future<void> _writeCurrentVersion(String version) async {
    try {
      final file = File(path.join(_appSupportPath, _stateFileName));
      final jsonStr = const JsonEncoder.withIndent('  ').convert({
        'version': version,
        'updatedAt': DateTime.now().toIso8601String(),
      });
      await file.writeAsString(jsonStr);
    } catch (e) {
      _logger.warning('写入迁移状态失败: $e');
    }
  }
}
