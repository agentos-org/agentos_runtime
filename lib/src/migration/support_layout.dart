import 'dart:io';

import 'package:path/path.dart' as path;

/// Application Support 精简布局约定（0.5.3+）
///
/// 新根目录名：[rootFolderName]（不再使用完整 Bundle ID / Company\Product）。
/// 应用子目录：[appDirName] / [iappDirName]（原 `bundled_apps` / `installed_apps`）。
class SupportLayout {
  SupportLayout._();

  /// 精简后的数据根文件夹名
  static const String rootFolderName = 'com.litevar.agentos';

  /// 内置应用沙盒目录（原 `bundled_apps`）
  static const String appDirName = 'app';

  /// 已安装应用沙盒目录（原 `installed_apps`）
  static const String iappDirName = 'iapp';

  static const String legacyBundledAppsDirName = 'bundled_apps';
  static const String legacyInstalledAppsDirName = 'installed_apps';

  static const String migrationStateFileName = 'migration_state.json';

  /// 由旧 Support 路径推导规范数据根
  ///
  /// - macOS/Linux: `{Application Support}/com.litevar.agentos`
  /// - Windows: `%APPDATA%\com.litevar.agentos`（单层，与 mac 对齐）
  static String canonicalDataDirFromLegacy(String legacySupportPath) {
    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA'];
      if (appData != null && appData.trim().isNotEmpty) {
        return path.join(appData, rootFolderName);
      }
      return path.join(
        path.dirname(path.dirname(legacySupportPath)),
        rootFolderName,
      );
    }
    return path.join(path.dirname(legacySupportPath), rootFolderName);
  }

  static String appDir(String dataDir) => path.join(dataDir, appDirName);

  static String iappDir(String dataDir) => path.join(dataDir, iappDirName);

  /// 将落在旧根下的绝对路径改写到新根，并替换应用子目录名
  static String? rewriteAbsolutePath(
    String? raw, {
    required String newDataDir,
    required List<String> legacyDataDirs,
  }) {
    if (raw == null || raw.isEmpty) return raw;
    if (!path.isAbsolute(raw)) return raw;

    final normalized = path.normalize(raw);

    for (final legacy in legacyDataDirs) {
      final legacyNorm = path.normalize(legacy);
      if (!_pathEqualsOrWithin(normalized, legacyNorm)) continue;

      final relative = path.relative(normalized, from: legacyNorm);
      final parts = path.split(relative);
      if (parts.isNotEmpty) {
        if (parts.first == legacyBundledAppsDirName) {
          parts[0] = appDirName;
        } else if (parts.first == legacyInstalledAppsDirName) {
          parts[0] = iappDirName;
        }
      }
      return path.normalize(path.join(newDataDir, path.joinAll(parts)));
    }

    // 已在新根下但子目录仍为旧名
    final newNorm = path.normalize(newDataDir);
    if (_pathEqualsOrWithin(normalized, newNorm)) {
      final relative = path.relative(normalized, from: newNorm);
      final parts = path.split(relative);
      if (parts.isNotEmpty) {
        if (parts.first == legacyBundledAppsDirName) {
          parts[0] = appDirName;
          return path.normalize(path.join(newDataDir, path.joinAll(parts)));
        }
        if (parts.first == legacyInstalledAppsDirName) {
          parts[0] = iappDirName;
          return path.normalize(path.join(newDataDir, path.joinAll(parts)));
        }
      }
    }

    return raw;
  }

  static bool _pathEqualsOrWithin(String candidate, String root) {
    final c = path.normalize(candidate);
    final r = path.normalize(root);
    if (path.equals(c, r)) return true;
    final rel = path.relative(c, from: r);
    return rel != '.' && !rel.startsWith('..');
  }

  /// 目录是否含有需要迁移的有效数据
  static Future<bool> hasMeaningfulData(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return false;

    const markers = [
      migrationStateFileName,
      'hive_storage',
      '.hive',
      'models',
      appDirName,
      iappDirName,
      legacyBundledAppsDirName,
      legacyInstalledAppsDirName,
      'server_config.json',
      'apps_catalog_server.json',
      'dock_config.json',
      'system_prefs.json',
      'update_server_config.json',
    ];

    for (final name in markers) {
      final candidate = path.join(dirPath, name);
      if (await FileSystemEntity.isFile(candidate)) return true;
      final d = Directory(candidate);
      if (await d.exists()) {
        await for (final _ in d.list(followLinks: false)) {
          return true;
        }
      }
    }
    return false;
  }
}
