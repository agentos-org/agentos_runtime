import 'dart:io';

import 'package:path/path.dart' as path;

/// Slimmed Application Support / Cache layout convention (0.5.3+)
///
/// New root directory name: [rootFolderName] (the full Bundle ID / Company\Product is no longer used).
/// Windows drops the `AgentOS Desktop` level, and uses a single-level directory like macOS.
/// App subdirectories: [appDirName] / [iappDirName] (formerly `bundled_apps` / `installed_apps`).
class SupportLayout {
  SupportLayout._();

  /// Folder name of the slimmed data root
  static const String rootFolderName = 'com.litevar.agentos';

  /// Built-in app sandbox directory (formerly `bundled_apps`)
  static const String appDirName = 'app';

  /// Installed app sandbox directory (formerly `installed_apps`)
  static const String iappDirName = 'iapp';

  static const String legacyBundledAppsDirName = 'bundled_apps';
  static const String legacyInstalledAppsDirName = 'installed_apps';

  /// Old macOS Bundle ID directory name (Application Support / Caches)
  static const String legacyMacosBundleFolder =
      'com.litevar.agentos.desktop.agentosDesktop';

  /// Old Windows CompanyName directory (first level under `%APPDATA%` / `%LOCALAPPDATA%`)
  static const String legacyWindowsCompanyFolder =
      'com.litevar.agentos.desktop';

  /// Old Windows ProductName directory (this level is dropped after the slimming)
  static const String legacyWindowsProductFolder = 'AgentOS Desktop';

  /// Old Linux APPLICATION_ID directory name
  static const String legacyLinuxApplicationId =
      'com.litevar.agentos.desktop.agentos_desktop';

  /// Old Linux executable name directory (path_provider fallback)
  static const String legacyLinuxBinaryName = 'agentos_desktop';

  static const String migrationStateFileName = 'migration_state.json';

  /// Log subdirectory under the cache root
  static const String logsDirName = 'logs';

  /// Derive the canonical data root from the old Support path
  ///
  /// - macOS/Linux: `{Application Support}/com.litevar.agentos`
  /// - Windows: `%APPDATA%\com.litevar.agentos` (single level, aligned with mac)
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

  /// Derive the canonical cache root from the old cache path (same name as the data root; Windows also drops the Product level)
  ///
  /// - macOS: `~/Library/Caches/com.litevar.agentos`
  /// - Windows: `%LOCALAPPDATA%\com.litevar.agentos`
  /// - Linux: `~/.cache/com.litevar.agentos`
  static String canonicalCacheDirFromLegacy(String legacyCachePath) {
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData != null && localAppData.trim().isNotEmpty) {
        return path.join(localAppData, rootFolderName);
      }
      return path.join(
        path.dirname(path.dirname(legacyCachePath)),
        rootFolderName,
      );
    }
    return path.join(path.dirname(legacyCachePath), rootFolderName);
  }

  /// Canonical cache root of the current platform; returns null when the environment variable is missing
  static String? canonicalCacheDir() {
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.trim().isEmpty) return null;
      return path.join(localAppData, rootFolderName);
    }
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home == null || home.isEmpty) return null;
      return path.join(home, 'Library', 'Caches', rootFolderName);
    }
    final cacheHome = _linuxCacheHome();
    if (cacheHome == null) return null;
    return path.join(cacheHome, rootFolderName);
  }

  /// Old cache root used by Flutter / path_provider, for the 0.5.3 root-switch import
  static List<String> knownLegacyCacheDirs() {
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.trim().isEmpty) {
        return const [];
      }
      return [
        path.join(
          localAppData,
          legacyWindowsCompanyFolder,
          legacyWindowsProductFolder,
        ),
      ];
    }
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home == null || home.isEmpty) return const [];
      return [
        path.join(home, 'Library', 'Caches', legacyMacosBundleFolder),
      ];
    }
    final cacheHome = _linuxCacheHome();
    if (cacheHome == null) return const [];
    return [
      path.join(cacheHome, legacyLinuxApplicationId),
      path.join(cacheHome, legacyLinuxBinaryName),
    ];
  }

  static String logsDir(String cacheDir) => path.join(cacheDir, logsDirName);

  static String? _linuxCacheHome() {
    final xdg = Platform.environment['XDG_CACHE_HOME'];
    if (xdg != null && xdg.trim().isNotEmpty) return xdg;
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    return path.join(home, '.cache');
  }

  static String appDir(String dataDir) => path.join(dataDir, appDirName);

  static String iappDir(String dataDir) => path.join(dataDir, iappDirName);

  /// Rewrite absolute paths under the old root to the new root, and replace the app subdirectory names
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

    // Already under the new root but the subdirectory still has the old name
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

  /// Whether the directory contains valid data that needs migrating
  static Future<bool> hasMeaningfulData(String dirPath) async {
    final dir = Directory(dirPath);
    try {
      if (!await dir.exists()) return false;
    } catch (_) {
      return false;
    }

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
      try {
        final candidate = path.join(dirPath, name);
        if (await FileSystemEntity.isFile(candidate)) return true;
        final d = Directory(candidate);
        if (await d.exists()) {
          await for (final _ in d.list(followLinks: false)) {
            return true;
          }
        }
      } catch (_) {
        // A failed check of one marker is skipped, and the other markers are still examined
      }
    }
    return false;
  }
}
