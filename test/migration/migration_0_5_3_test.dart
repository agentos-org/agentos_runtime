import 'dart:convert';
import 'dart:io';

import 'package:agentos_runtime/agentos_runtime.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  group('SupportLayout', () {
    test('rewriteAbsolutePath maps bundled_apps and installed_apps', () {
      final legacy = path.join('/tmp', 'legacy-support');
      final next = path.join('/tmp', 'com.litevar.agentos');
      final bundled = path.join(legacy, 'bundled_apps', 'chat', 'bin');
      final installed = path.join(legacy, 'installed_apps', 'foo', 'app.json');

      expect(
        SupportLayout.rewriteAbsolutePath(
          bundled,
          newDataDir: next,
          legacyDataDirs: [legacy],
        ),
        path.join(next, 'app', 'chat', 'bin'),
      );
      expect(
        SupportLayout.rewriteAbsolutePath(
          installed,
          newDataDir: next,
          legacyDataDirs: [legacy],
        ),
        path.join(next, 'iapp', 'foo', 'app.json'),
      );
    });

    test('rewriteAbsolutePath leaves external paths unchanged', () {
      final legacy = path.join('/tmp', 'legacy-support');
      final next = path.join('/tmp', 'com.litevar.agentos');
      const external = '/Users/me/Downloads/model.gguf';
      expect(
        SupportLayout.rewriteAbsolutePath(
          external,
          newDataDir: next,
          legacyDataDirs: [legacy],
        ),
        external,
      );
    });

    test('canonicalCacheDirFromLegacy uses sibling com.litevar.agentos', () {
      final legacy = path.join(
        '/tmp',
        'Caches',
        SupportLayout.legacyMacosBundleFolder,
      );
      if (Platform.isWindows) {
        final local = Platform.environment['LOCALAPPDATA'];
        if (local == null || local.isEmpty) return;
        expect(
          SupportLayout.canonicalCacheDirFromLegacy(
            path.join(
              local,
              SupportLayout.legacyWindowsCompanyFolder,
              SupportLayout.legacyWindowsProductFolder,
            ),
          ),
          path.join(local, SupportLayout.rootFolderName),
        );
        return;
      }
      expect(
        SupportLayout.canonicalCacheDirFromLegacy(legacy),
        path.join('/tmp', 'Caches', SupportLayout.rootFolderName),
      );
    });
  });

  group('Migration053', () {
    late Directory tempRoot;
    late String legacyDir;
    late String dataDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('agentos_m053_');
      legacyDir = path.join(tempRoot.path, 'legacy-support');
      dataDir = path.join(tempRoot.path, SupportLayout.rootFolderName);
      await Directory(legacyDir).create(recursive: true);
    });

    tearDown(() async {
      if (HiveStorage.isInitialized) {
        await HiveStorage.close();
      }
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('importLegacyIfNeeded moves tree and renames app dirs', () async {
      final bundled = Directory(path.join(legacyDir, 'bundled_apps', 'chat'));
      await bundled.create(recursive: true);
      await File(path.join(bundled.path, 'app.json'))
          .writeAsString('{"id":"chat"}');

      final installed =
          Directory(path.join(legacyDir, 'installed_apps', 'store-app'));
      await installed.create(recursive: true);
      await File(path.join(installed.path, 'app.json'))
          .writeAsString('{"id":"store-app"}');
      await File(path.join(legacyDir, 'installed_apps', 'apps.json'))
          .writeAsString(jsonEncode({
        'apps': [
          {
            'id': 'store-app',
            'externalPath':
                path.join(legacyDir, 'installed_apps', 'store-app', 'bin'),
          }
        ],
      }));

      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );
      await Directory(path.join(legacyDir, 'hive_storage'))
          .create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'marker.txt'))
          .writeAsString('ok');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      // After a whole-tree rename it is still the old directory name; 0.5.3 migrate() renames it again to app/iapp
      expect(
        await Directory(path.join(dataDir, 'bundled_apps', 'chat')).exists(),
        isTrue,
      );
      expect(
        await Directory(path.join(dataDir, 'installed_apps', 'store-app'))
            .exists(),
        isTrue,
      );
      expect(
        await File(path.join(dataDir, 'migration_state.json')).exists(),
        isTrue,
      );
      expect(
        await File(path.join(dataDir, 'hive_storage', 'marker.txt')).exists(),
        isTrue,
      );
      expect(await Directory(legacyDir).exists(), isFalse);
    });

    test('import falls back to partial copy when full tree rename is blocked',
        () async {
      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'box.hive'))
          .writeAsString('legacy-hive');
      await Directory(path.join(legacyDir, 'models')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'a.gguf')).writeAsString('model');
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );

      // Simulate a failed whole-tree rename on Windows: the target path is occupied by a file with the same name
      await File(dataDir).writeAsString('blocks-rename');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      expect(
        await File(path.join(dataDir, 'hive_storage', 'box.hive')).exists(),
        isTrue,
      );
      expect(await File(path.join(dataDir, 'models', 'a.gguf')).exists(), isTrue);
      expect(await Directory(legacyDir).exists(), isFalse);
    });

    test('importLegacyIfNeeded never throws on unwritable target parent',
        () async {
      // Windows has no /dev/null semantics; only verify on Unix that the outer try swallows the exception
      if (Platform.isWindows) return;

      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'box.hive'))
          .writeAsString('data');

      // /dev/null is a file and no directory can be created under it; the outer try should swallow the exception
      await Migration053.importLegacyIfNeeded(
        dataDir: path.join('/dev/null', 'com.litevar.agentos'),
        legacyDataDirs: [legacyDir],
      );

      // The source data must not be deleted by mistake (the import could not be completed)
      expect(
        await File(path.join(legacyDir, 'hive_storage', 'box.hive')).exists(),
        isTrue,
      );
    });

    test('import recovers from incomplete marker and failed boot residue',
        () async {
      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'real.txt'))
          .writeAsString('legacy');
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );

      // Simulate: after an interrupted previous import, the Kernel has already written .hive into the empty target
      await Directory(path.join(dataDir, '.hive')).create(recursive: true);
      await File(path.join(dataDir, '.hive', 'kernel_memory.sqlite'))
          .writeAsString('empty');
      final marker = File(
        path.join(
          path.dirname(dataDir),
          '.${path.basename(dataDir)}.importing_053',
        ),
      );
      await marker.writeAsString('{"interrupted":true}');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      expect(
        await File(path.join(dataDir, 'hive_storage', 'real.txt')).exists(),
        isTrue,
      );
      expect(await marker.exists(), isFalse);
      expect(await Directory(legacyDir).exists(), isFalse);
    });

    test('import recovers when both dataDir and legacy have partial data',
        () async {
      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'full.txt'))
          .writeAsString('full-legacy');
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );
      await Directory(path.join(legacyDir, 'models')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'big.gguf'))
          .writeAsString('model-bytes');

      // Item-by-item MOVE interrupted: hive_storage has been moved to the new root, and that directory on the legacy side is empty / partially missing
      await Directory(path.join(dataDir, 'hive_storage')).create(recursive: true);
      await File(path.join(dataDir, 'hive_storage', 'only-in-new.txt'))
          .writeAsString('must-not-lose');
      await Directory(path.join(dataDir, '.hive')).create(recursive: true);
      await File(path.join(dataDir, '.hive', 'kernel_memory.sqlite'))
          .writeAsString('empty');
      final marker = File(
        path.join(
          path.dirname(dataDir),
          '.${path.basename(dataDir)}.importing_053',
        ),
      );
      await marker.writeAsString('{"interrupted":true}');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      // After rescue + re-import: both legacy-only and dataDir-only items should be in the new root
      expect(
        await File(path.join(dataDir, 'hive_storage', 'full.txt')).exists(),
        isTrue,
      );
      expect(
        await File(path.join(dataDir, 'hive_storage', 'only-in-new.txt'))
            .exists(),
        isTrue,
      );
      expect(
        await File(path.join(dataDir, 'models', 'big.gguf')).exists(),
        isTrue,
      );
      expect(await marker.exists(), isFalse);
      expect(await Directory(legacyDir).exists(), isFalse);
    });

    test('import rescues moved-only hive_storage before wiping dataDir',
        () async {
      // Simulate: hive_storage has been MOVEd away from legacy, and legacy no longer has the directory
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );
      await Directory(path.join(legacyDir, 'models')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'a.gguf')).writeAsString('m');

      await Directory(path.join(dataDir, 'hive_storage')).create(recursive: true);
      await File(path.join(dataDir, 'hive_storage', 'box.hive'))
          .writeAsString('critical-hive');
      final marker = File(
        path.join(
          path.dirname(dataDir),
          '.${path.basename(dataDir)}.importing_053',
        ),
      );
      await marker.writeAsString('{"interrupted":true}');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      expect(
        await File(path.join(dataDir, 'hive_storage', 'box.hive')).exists(),
        isTrue,
      );
      expect(await File(path.join(dataDir, 'models', 'a.gguf')).exists(), isTrue);
      expect(await Directory(legacyDir).exists(), isFalse);
    });

    test('import rescues unique staging dirs before wiping them', () async {
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );
      await Directory(path.join(legacyDir, 'models')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'a.gguf')).writeAsString('m');

      final stagingDir = '$dataDir.__importing_053';
      await Directory(path.join(stagingDir, 'hive_storage'))
          .create(recursive: true);
      await File(path.join(stagingDir, 'hive_storage', 'box.hive'))
          .writeAsString('critical-hive');
      final marker = File(
        path.join(
          path.dirname(dataDir),
          '.${path.basename(dataDir)}.importing_053',
        ),
      );
      await marker.writeAsString('{"interrupted":true}');

      await Migration053.importLegacyIfNeeded(
        dataDir: dataDir,
        legacyDataDirs: [legacyDir],
      );

      expect(
        await File(path.join(dataDir, 'hive_storage', 'box.hive')).exists(),
        isTrue,
      );
      expect(await File(path.join(dataDir, 'models', 'a.gguf')).exists(), isTrue);
      expect(await Directory(legacyDir).exists(), isFalse);
      expect(await Directory(stagingDir).exists(), isFalse);
    });

    test('pruneLegacyKeepingUncopied keeps only failed files', () async {
      await Directory(path.join(legacyDir, 'models', 'ok')).create(recursive: true);
      await Directory(path.join(legacyDir, 'models', 'bad')).create(recursive: true);
      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'ok', 'a.gguf'))
          .writeAsString('copied');
      await File(path.join(legacyDir, 'models', 'bad', 'b.gguf'))
          .writeAsString('skipped');
      await File(path.join(legacyDir, 'hive_storage', 'box.hive'))
          .writeAsString('hive');
      await File(path.join(legacyDir, 'root.txt')).writeAsString('root-ok');

      // dest already has successfully copied items; bad/b.gguf is missing; root.txt with a mismatched size is considered unsuccessful
      await Directory(path.join(dataDir, 'models', 'ok')).create(recursive: true);
      await Directory(path.join(dataDir, 'hive_storage')).create(recursive: true);
      await File(path.join(dataDir, 'models', 'ok', 'a.gguf'))
          .writeAsString('copied');
      await File(path.join(dataDir, 'hive_storage', 'box.hive'))
          .writeAsString('hive');
      await File(path.join(dataDir, 'root.txt')).writeAsString('x');

      await Migration053.pruneLegacyKeepingUncopied(
        legacy: legacyDir,
        dest: dataDir,
      );

      expect(await File(path.join(legacyDir, 'models', 'ok', 'a.gguf')).exists(),
          isFalse);
      expect(await Directory(path.join(legacyDir, 'models', 'ok')).exists(),
          isFalse);
      expect(
        await File(path.join(legacyDir, 'models', 'bad', 'b.gguf')).readAsString(),
        'skipped',
      );
      expect(await File(path.join(legacyDir, 'hive_storage', 'box.hive')).exists(),
          isFalse);
      expect(await Directory(path.join(legacyDir, 'hive_storage')).exists(),
          isFalse);
      expect(await File(path.join(legacyDir, 'root.txt')).readAsString(),
          'root-ok');
      expect(await Directory(legacyDir).exists(), isTrue);
    });

    test('prune keeps whole sandbox app when any file failed', () async {
      await Directory(path.join(legacyDir, 'bundled_apps', 'chat', 'bin'))
          .create(recursive: true);
      await Directory(path.join(legacyDir, 'bundled_apps', 'ok-app'))
          .create(recursive: true);
      await Directory(path.join(legacyDir, 'installed_apps', 'store-app'))
          .create(recursive: true);
      await File(path.join(legacyDir, 'bundled_apps', 'chat', 'ok.txt'))
          .writeAsString('copied');
      await File(path.join(legacyDir, 'bundled_apps', 'chat', 'bin', 'bad.bin'))
          .writeAsString('skipped');
      await File(path.join(legacyDir, 'bundled_apps', 'ok-app', 'a.txt'))
          .writeAsString('ok');
      await File(path.join(legacyDir, 'installed_apps', 'store-app', 'a.txt'))
          .writeAsString('copied');
      await File(path.join(legacyDir, 'installed_apps', 'store-app', 'b.txt'))
          .writeAsString('skipped');
      await File(path.join(legacyDir, 'installed_apps', 'apps.json'))
          .writeAsString(jsonEncode({
        'apps': [
          {'id': 'store-app', 'folder': 'store-app'},
          {'id': 'kept', 'folder': 'kept'},
        ],
      }));
      await Directory(path.join(legacyDir, 'models')).create(recursive: true);
      await File(path.join(legacyDir, 'models', 'ok.gguf')).writeAsString('m');

      await Directory(path.join(dataDir, 'app', 'chat', 'bin'))
          .create(recursive: true);
      await Directory(path.join(dataDir, 'app', 'ok-app')).create(recursive: true);
      await Directory(path.join(dataDir, 'iapp', 'store-app'))
          .create(recursive: true);
      await Directory(path.join(dataDir, 'models')).create(recursive: true);
      await File(path.join(dataDir, 'app', 'chat', 'ok.txt'))
          .writeAsString('copied');
      await File(path.join(dataDir, 'app', 'ok-app', 'a.txt')).writeAsString('ok');
      await File(path.join(dataDir, 'iapp', 'store-app', 'a.txt'))
          .writeAsString('copied');
      await File(path.join(dataDir, 'iapp', 'apps.json'))
          .writeAsString(jsonEncode({
        'apps': [
          {'id': 'store-app', 'folder': 'store-app'},
          {'id': 'kept', 'folder': 'kept'},
        ],
      }));
      await File(path.join(dataDir, 'models', 'ok.gguf')).writeAsString('m');

      await Migration053.pruneLegacyKeepingUncopied(
        legacy: legacyDir,
        dest: dataDir,
      );

      expect(
        await File(path.join(legacyDir, 'bundled_apps', 'chat', 'ok.txt'))
            .readAsString(),
        'copied',
      );
      expect(
        await File(path.join(legacyDir, 'bundled_apps', 'chat', 'bin', 'bad.bin'))
            .readAsString(),
        'skipped',
      );
      expect(
        await Directory(path.join(legacyDir, 'bundled_apps', 'ok-app')).exists(),
        isFalse,
      );
      expect(
        await File(path.join(legacyDir, 'installed_apps', 'store-app', 'a.txt'))
            .readAsString(),
        'copied',
      );
      expect(
        await File(path.join(legacyDir, 'installed_apps', 'store-app', 'b.txt'))
            .readAsString(),
        'skipped',
      );
      expect(
        await File(path.join(legacyDir, 'installed_apps', 'apps.json')).exists(),
        isFalse,
      );
      expect(await File(path.join(legacyDir, 'models', 'ok.gguf')).exists(),
          isFalse);
      expect(await Directory(path.join(dataDir, 'app', 'chat')).exists(), isFalse);
      expect(await Directory(path.join(dataDir, 'app', 'ok-app')).exists(), isTrue);
      expect(
        await Directory(path.join(dataDir, 'iapp', 'store-app')).exists(),
        isFalse,
      );
      final destApps = jsonDecode(
        await File(path.join(dataDir, 'iapp', 'apps.json')).readAsString(),
      ) as Map<String, dynamic>;
      final destIds = (destApps['apps'] as List)
          .map((e) => (e as Map)['id'] as String)
          .toList();
      expect(destIds, ['kept']);
    });

    test('prune keeps apps.json when leftover remains after full app copy',
        () async {
      await Directory(path.join(legacyDir, 'installed_apps', 'ok-app'))
          .create(recursive: true);
      await File(path.join(legacyDir, 'installed_apps', 'ok-app', 'a.txt'))
          .writeAsString('ok');
      await File(path.join(legacyDir, 'installed_apps', 'apps.json'))
          .writeAsString(jsonEncode({
        'apps': [
          {'id': 'ok-app', 'folder': 'ok-app'},
        ],
      }));
      await Directory(path.join(dataDir, 'iapp', 'ok-app'))
          .create(recursive: true);
      await File(path.join(dataDir, 'iapp', 'ok-app', 'a.txt'))
          .writeAsString('ok');
      await File(path.join(dataDir, 'iapp', 'apps.json')).writeAsString(
        jsonEncode({
          'apps': [
            {'id': 'ok-app', 'folder': 'ok-app'},
          ],
        }),
      );

      final leftoverParent = path.join(legacyDir, 'installed_apps');
      try {
        if (!Platform.isWindows) {
          await Process.run('chmod', ['a-w', leftoverParent]);
        }
        await Migration053.pruneLegacyKeepingUncopied(
          legacy: legacyDir,
          dest: dataDir,
        );
      } finally {
        if (!Platform.isWindows) {
          await Process.run('chmod', ['u+w', leftoverParent]);
        }
      }

      final destApps = jsonDecode(
        await File(path.join(dataDir, 'iapp', 'apps.json')).readAsString(),
      ) as Map<String, dynamic>;
      final destIds = (destApps['apps'] as List)
          .map((e) => (e as Map)['id'] as String)
          .toList();
      expect(destIds, ['ok-app']);
    });

    test('migrate renames in-place and rewrites apps.json paths', () async {
      await Directory(dataDir).create(recursive: true);
      await Directory(path.join(dataDir, 'bundled_apps', 'chat'))
          .create(recursive: true);
      await Directory(path.join(dataDir, 'installed_apps', 'foo'))
          .create(recursive: true);
      final appsJson = File(path.join(dataDir, 'installed_apps', 'apps.json'));
      await appsJson.writeAsString(jsonEncode({
        'apps': [
          {
            'id': 'foo',
            'externalPath': path.join(dataDir, 'installed_apps', 'foo', 'bin'),
          }
        ],
      }));

      // Bind a host so rewrite can see RuntimeEnv if needed
      RuntimeEnv.bind(_TestHost(dataDir: dataDir));

      final migration = Migration053();
      await migration.migrate(dataDir);

      expect(await Directory(path.join(dataDir, 'app', 'chat')).exists(), isTrue);
      expect(await Directory(path.join(dataDir, 'iapp', 'foo')).exists(), isTrue);
      expect(
        await Directory(path.join(dataDir, 'bundled_apps')).exists(),
        isFalse,
      );
      expect(
        await Directory(path.join(dataDir, 'installed_apps')).exists(),
        isFalse,
      );

      final rewritten = jsonDecode(
        await File(path.join(dataDir, 'iapp', 'apps.json')).readAsString(),
      ) as Map<String, dynamic>;
      final externalPath =
          (rewritten['apps'] as List).first['externalPath'] as String;
      expect(externalPath, path.join(dataDir, 'iapp', 'foo', 'bin'));
    });

    test('MigrationRunner peeks legacy state and runs only 0.5.3', () async {
      await Directory(path.join(legacyDir, 'bundled_apps'))
          .create(recursive: true);
      await File(path.join(legacyDir, 'bundled_apps', '.keep')).writeAsString('');
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0', 'updatedAt': '2026-01-01T00:00:00.000'}),
      );

      RuntimeEnv.bind(
        _TestHost(dataDir: dataDir),
        legacyDataDirs: [legacyDir],
      );

      final runner = MigrationRunner(
        appSupportPath: dataDir,
        legacyDataDirs: [legacyDir],
        migrations: allMigrations,
      );

      final count = await runner.run(
        ensureHive: () => HiveStorage.init(dataDir),
      );

      expect(count, 1);
      final state = jsonDecode(
        await File(path.join(dataDir, 'migration_state.json')).readAsString(),
      ) as Map<String, dynamic>;
      expect(state['version'], '0.5.3');
      expect(await Directory(path.join(dataDir, 'app')).exists(), isTrue);
      expect(await Directory(path.join(dataDir, 'iapp')).exists(), isTrue);
    });

    test('importLegacyCacheIfNeeded moves entire cache tree', () async {
      final legacyCache = path.join(tempRoot.path, 'old-cache');
      final cacheDir = path.join(tempRoot.path, 'new-cache');
      final oldLog = File(
        path.join(legacyCache, 'logs', 'agentos', 'agentos_2026-01-01.log'),
      );
      await oldLog.create(recursive: true);
      await oldLog.writeAsString('old-log');
      await File(path.join(legacyCache, 'keep.txt')).writeAsString('sparkle');
      final sparkleState = File(
        path.join(legacyCache, 'org.sparkle-project.Sparkle', 'state'),
      );
      await sparkleState.create(recursive: true);
      await sparkleState.writeAsString('sparkle-state');

      await Migration053.importLegacyCacheIfNeeded(
        cacheDir: cacheDir,
        legacyCacheDirs: [legacyCache],
      );

      expect(
        await File(
          path.join(cacheDir, 'logs', 'agentos', 'agentos_2026-01-01.log'),
        ).readAsString(),
        'old-log',
      );
      expect(await File(path.join(cacheDir, 'keep.txt')).readAsString(), 'sparkle');
      expect(
        await File(
          path.join(cacheDir, 'org.sparkle-project.Sparkle', 'state'),
        ).readAsString(),
        'sparkle-state',
      );
      expect(await Directory(legacyCache).exists(), isFalse);
    });

    test('importLegacyCacheIfNeeded flattens nested Windows product folder',
        () async {
      final companyDir = path.join(
        tempRoot.path,
        SupportLayout.legacyWindowsCompanyFolder,
      );
      final legacyCache = path.join(
        companyDir,
        SupportLayout.legacyWindowsProductFolder,
      );
      final cacheDir = path.join(tempRoot.path, SupportLayout.rootFolderName);
      final oldLog = File(
        path.join(legacyCache, 'logs', 'agentos', 'agentos_2026-01-01.log'),
      );
      await oldLog.create(recursive: true);
      await oldLog.writeAsString('win-log');
      await File(path.join(legacyCache, 'extra.bin')).writeAsString('payload');

      await Migration053.importLegacyCacheIfNeeded(
        cacheDir: cacheDir,
        legacyCacheDirs: [legacyCache],
      );

      expect(
        await File(
          path.join(cacheDir, 'logs', 'agentos', 'agentos_2026-01-01.log'),
        ).readAsString(),
        'win-log',
      );
      expect(
        await File(path.join(cacheDir, 'extra.bin')).readAsString(),
        'payload',
      );
      expect(await Directory(legacyCache).exists(), isFalse);
      expect(await Directory(companyDir).exists(), isFalse);
    });

    test('importLegacyCacheIfNeeded does not overwrite existing dest files',
        () async {
      final legacyCache = path.join(tempRoot.path, 'old-cache');
      final cacheDir = path.join(tempRoot.path, 'new-cache');
      final oldSameDay = File(
        path.join(legacyCache, 'logs', 'agentos', 'agentos_2026-01-01.log'),
      );
      await oldSameDay.create(recursive: true);
      await oldSameDay.writeAsString('old');
      final destSameDay = File(
        path.join(cacheDir, 'logs', 'agentos', 'agentos_2026-01-01.log'),
      );
      await destSameDay.create(recursive: true);
      await destSameDay.writeAsString('new');
      await File(path.join(legacyCache, 'logs', 'agentos', 'older.log'))
          .writeAsString('keep-me');
      await File(path.join(legacyCache, 'keep.txt')).writeAsString('sparkle');

      await Migration053.importLegacyCacheIfNeeded(
        cacheDir: cacheDir,
        legacyCacheDirs: [legacyCache],
      );

      expect(await destSameDay.readAsString(), 'new');
      expect(
        await File(path.join(cacheDir, 'logs', 'agentos', 'older.log'))
            .readAsString(),
        'keep-me',
      );
      expect(await File(path.join(cacheDir, 'keep.txt')).readAsString(), 'sparkle');
    });
  });
}

class _TestHost implements RuntimeHost {
  _TestHost({required this.dataDir});

  @override
  final String dataDir;

  @override
  List<String> get binSearchPaths => const [];

  @override
  String? serviceLogDir(String serviceName) => null;

  @override
  Future<String> loadAsset(String key) async => '';

  @override
  void notify(RuntimeNotification notification) {}

  @override
  RuntimeProfile get profile => RuntimeProfile.desktop;
}
