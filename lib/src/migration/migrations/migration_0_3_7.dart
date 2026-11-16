import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../migration.dart';

/// Keep consistent with `apps` in `assets/bin/bundled_apps/manifest.json` (assets cannot be read during migration, so it must be synced manually)
const _kManifestBundledIds = {
  'agentos-chat',
  'fenn-files',
  'bret-browser',
  'cory-text',
};

/// Move the non-built-in Agent Store apps from `bundled_apps` to `installed_apps`, merge the legacy `metadata.json` into `app.json`,
/// and tidy `installed_apps/apps.json` and the old flat external installs into an `{id, folder}` registry.
class Migration037 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.3.7';

  @override
  String get description => 'Agent Store 与外部应用迁移至 installed_apps 布局';

  @override
  Future<void> migrate(String appSupportPath) async {
    final bundledRoot = path.join(appSupportPath, 'bundled_apps');
    final installedRoot = path.join(appSupportPath, 'installed_apps');
    await Directory(installedRoot).create(recursive: true);

    await _moveNonManifestCatalogFromBundledToInstalled(bundledRoot, installedRoot);
    await _mergeMetadataIntoAppJsonUnderInstalled(installedRoot);
    await _migrateLegacyAppsJson(installedRoot);

    try {
      final legacyInstalledIcons = Directory(path.join(installedRoot, 'icons'));
      if (await legacyInstalledIcons.exists()) {
        await legacyInstalledIcons.delete(recursive: true);
      }
    } catch (_) {}
    try {
      final legacyBundledIcons = Directory(path.join(bundledRoot, 'icons'));
      if (await legacyBundledIcons.exists()) {
        await legacyBundledIcons.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> _moveNonManifestCatalogFromBundledToInstalled(String bundledRoot, String installedRoot) async {
    final bundledDir = Directory(bundledRoot);
    if (!await bundledDir.exists()) return;

    await for (final entity in bundledDir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = path.basename(entity.path);
      if (name == 'icons' || name.startsWith('.')) continue;
      if (_kManifestBundledIds.contains(name)) continue;

      final marker = File(path.join(entity.path, 'app.json'));
      if (!await marker.exists()) continue;

      final dest = Directory(path.join(installedRoot, name));
      if (await dest.exists()) {
        await dest.delete(recursive: true);
      }
      try {
        await entity.rename(dest.path);
        _logger.info('已迁移目录应用: $bundledRoot/$name -> ${dest.path}');
      } catch (e) {
        _logger.warning('rename 失败，尝试复制删除: $name ($e)');
        await _copyDirectoryRecursive(Directory(entity.path), dest);
        await entity.delete(recursive: true);
        _logger.info('已复制迁移目录应用: $name');
      }
    }
  }

  Future<void> _mergeMetadataIntoAppJsonUnderInstalled(String installedRoot) async {
    final dir = Directory(installedRoot);
    if (!await dir.exists()) return;

    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final folder = path.basename(entity.path);
      if (folder == 'icons') continue;

      final metaPath = path.join(entity.path, 'metadata.json');
      final appJsonPath = path.join(entity.path, 'app.json');
      final appJsonFile = File(appJsonPath);
      if (!await File(metaPath).exists() || !await appJsonFile.exists()) continue;

      try {
        final meta = jsonDecode(await File(metaPath).readAsString()) as Map<String, dynamic>;
        final doc = jsonDecode(await appJsonFile.readAsString()) as Map<String, dynamic>;
        final merged = !doc.containsKey('platforms')
            ? Map<String, dynamic>.from(meta)
            : {...meta, ...doc};
        await appJsonFile.writeAsString(const JsonEncoder.withIndent('  ').convert(merged));
        await File(metaPath).delete();
        _logger.fine('已合并 metadata.json -> app.json: $folder');
      } catch (e) {
        _logger.warning('合并 metadata 失败 $folder: $e');
      }
    }
  }

  Future<void> _migrateLegacyAppsJson(String installedRoot) async {
    final appsJson = File(path.join(installedRoot, 'apps.json'));
    if (!await appsJson.exists()) {
      await _rebuildAppsJsonFromDisk(installedRoot, appsJson);
      return;
    }

    List<dynamic>? appsList;
    try {
      final raw = jsonDecode(await appsJson.readAsString()) as Map<String, dynamic>;
      appsList = raw['apps'] as List<dynamic>?;
    } catch (e) {
      _logger.warning('读取 apps.json 失败: $e');
      await _rebuildAppsJsonFromDisk(installedRoot, appsJson);
      return;
    }

    if (appsList == null) {
      await _rebuildAppsJsonFromDisk(installedRoot, appsJson);
      return;
    }

    final platform = _currentPlatformKey();
    final out = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    for (final raw in appsList) {
      if (raw is! Map<String, dynamic>) continue;
      final m = raw;
      if (m.containsKey('folder') && m['id'] is String && !m.containsKey('externalPath')) {
        final id = m['id'] as String;
        seenIds.add(id);
        out.add({'id': id, 'folder': m['folder'] as String});
        continue;
      }

      final id = m['id'] as String?;
      final externalPath = m['externalPath'] as String?;
      if (id == null || externalPath == null) continue;

      final folder = _sanitizeFolderName(id);
      if (seenIds.contains(id)) continue;

      final root = Directory(path.join(installedRoot, folder));
      final alreadyLayout = await File(path.join(root.path, 'app.json')).exists();
      if (alreadyLayout) {
        seenIds.add(id);
        out.add({'id': id, 'folder': folder});
        continue;
      }

      if (platform == null) {
        seenIds.add(id);
        out.add({'id': id, 'folder': folder});
        continue;
      }

      try {
        if (await Directory(externalPath).exists() || await File(externalPath).exists()) {
          if (await root.exists()) {
            await root.delete(recursive: true);
          }
          await root.create(recursive: true);
          final platDir = Directory(path.join(root.path, platform));
          await platDir.create(recursive: true);

          String relBinary;
          if (await Directory(externalPath).exists()) {
            final baseName = path.basename(externalPath);
            await _copyDirectoryRecursive(Directory(externalPath), Directory(path.join(platDir.path, baseName)));
            relBinary = '$platform/$baseName'.replaceAll('\\', '/');
            try {
              if (!Platform.isWindows) {
                final installedBin = path.join(platDir.path, baseName);
                await Process.run('chmod', ['+x', installedBin]);
              }
            } catch (_) {}
          } else {
            final name = path.basename(externalPath);
            await File(externalPath).copy(path.join(platDir.path, name));
            if (!Platform.isWindows) {
              await Process.run('chmod', ['+x', path.join(platDir.path, name)]);
            }
            relBinary = '$platform/$name'.replaceAll('\\', '/');
          }

          final meta = <String, dynamic>{
            'id': id,
            'name': m['name'] as String? ?? id,
            'version': m['version']?.toString() ?? '1.0.0',
            'platforms': {platform: relBinary},
            'installSource': 'external',
            'iconColor': m['iconColor'] as int? ?? 0xFFFFFFFF,
            'iconBackground': m['iconBackground'] as int? ?? 0xFF808080,
            'defaultWidth': (m['defaultWidth'] as num?)?.toDouble() ?? 800,
            'defaultHeight': (m['defaultHeight'] as num?)?.toDouble() ?? 600,
            'minWidth': (m['minWidth'] as num?)?.toDouble() ?? 400,
            'minHeight': (m['minHeight'] as num?)?.toDouble() ?? 300,
            if (m['description'] != null) 'description': m['description'],
          };

          final imagePath = m['imagePath'] as String?;
          if (imagePath != null && await File(imagePath).exists()) {
            await File(imagePath).copy(path.join(root.path, 'icon.png'));
          }

          await File(path.join(root.path, 'app.json')).writeAsString(
            const JsonEncoder.withIndent('  ').convert(meta),
          );

          try {
            final normRoot = path.normalize(installedRoot) + path.separator;
            final normEx = path.normalize(externalPath);
            final normNew = path.normalize(root.path);
            if (normEx.startsWith(normRoot) && normEx != normNew) {
              final oldDir = Directory(externalPath);
              final oldFile = File(externalPath);
              if (await oldDir.exists() && oldDir.path != root.path) {
                await oldDir.delete(recursive: true);
              } else if (await oldFile.exists()) {
                await oldFile.delete();
              }
            }
          } catch (e) {
            _logger.fine('清理旧扁平路径时跳过: $e');
          }

          seenIds.add(id);
          out.add({'id': id, 'folder': folder});
          _logger.info('已重组外部安装为布局: $id -> $folder');
        }
      } catch (e) {
        _logger.warning('迁移单条应用失败 $id: $e');
      }
    }

    await _appendDiskOnlyLayouts(installedRoot, out, seenIds);
    await appsJson.writeAsString(const JsonEncoder.withIndent('  ').convert({'apps': out}));
  }

  Future<void> _appendDiskOnlyLayouts(
    String installedRoot,
    List<Map<String, dynamic>> out,
    Set<String> seenIds,
  ) async {
    final dir = Directory(installedRoot);
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final folder = path.basename(entity.path);
      if (folder == 'icons') continue;
      if (!await File(path.join(entity.path, 'app.json')).exists()) continue;

      Map<String, dynamic> pointer;
      try {
        pointer = jsonDecode(await File(path.join(entity.path, 'app.json')).readAsString()) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final id = pointer['id'] as String? ?? folder;
      if (seenIds.contains(id)) continue;
      seenIds.add(id);
      out.add({'id': id, 'folder': folder});
    }
  }

  Future<void> _rebuildAppsJsonFromDisk(String installedRoot, File appsJson) async {
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    await _appendDiskOnlyLayouts(installedRoot, out, seen);
    await appsJson.writeAsString(const JsonEncoder.withIndent('  ').convert({'apps': out}));
  }

  static String _sanitizeFolderName(String raw) {
    var s = raw.replaceAll(RegExp(r'[/\\\?\%\*:\|"<>]'), '_');
    if (s.isEmpty) s = 'app';
    return s;
  }

  static Future<void> _copyDirectoryRecursive(Directory source, Directory destination) async {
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

  /// Current platform key (`darwin-arm64` / `windows-x64` / `linux-arm64`, etc.)
  ///
  /// The original implementation lived in desktop's AppsCatalogClient and was inlined after moving to the runtime,
  /// to avoid depending on the desktop app catalog module.
  static String? _currentPlatformKey() {
    String os;
    if (Platform.isMacOS) {
      os = 'darwin';
    } else if (Platform.isLinux) {
      os = 'linux';
    } else if (Platform.isWindows) {
      os = 'windows';
    } else {
      return null;
    }

    final ver = Platform.version;
    final arch = (ver.contains('arm64') || ver.contains('aarch64'))
        ? 'arm64'
        : 'x64';
    return '$os-$arch';
  }
}
