import 'dart:io';

import 'package:path/path.dart' as path;

/// Application Support / Cache 精简布局约定（0.5.3+）
///
/// 新根目录名：[rootFolderName]（不再使用完整 Bundle ID / Company\Product）。
/// Windows 取消 `AgentOS Desktop` 这一层，与 mac 一样单层目录。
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

  /// 旧 macOS Bundle ID 目录名（Application Support / Caches）
  static const String legacyMacosBundleFolder =
      'com.litevar.agentos.desktop.agentosDesktop';

  /// 旧 Windows CompanyName 目录（`%APPDATA%` / `%LOCALAPPDATA%` 下第一层）
  static const String legacyWindowsCompanyFolder =
      'com.litevar.agentos.desktop';

  /// 旧 Windows ProductName 目录（精简后取消这一层）
  static const String legacyWindowsProductFolder = 'AgentOS Desktop';

  /// 旧 Linux APPLICATION_ID 目录名
  static const String legacyLinuxApplicationId =
      'com.litevar.agentos.desktop.agentos_desktop';

  /// 旧 Linux 可执行文件名目录（path_provider 回退）
  static const String legacyLinuxBinaryName = 'agentos_desktop';

  static const String migrationStateFileName = 'migration_state.json';

  /// cache 根下的日志子目录
  static const String logsDirName = 'logs';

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

  /// 由旧 cache 路径推导规范 cache 根（与数据根同名，Windows 同样取消 Product 层）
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

  /// 当前平台的规范 cache 根；环境变量缺失时返回 null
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

  /// Flutter / path_provider 使用的旧 cache 根，供 0.5.3 换根导入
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
        // 单个 marker 检查失败则跳过，继续看其它标记
      }
    }
    return false;
  }
}
