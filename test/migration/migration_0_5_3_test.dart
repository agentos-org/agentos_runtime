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

    test('SandboxAppProcessKiller no-ops on empty dirs', () async {
      final missing = path.join(tempRoot.path, 'no-such-root');
      final count = await SandboxAppProcessKiller.closeAppsUnderDataRoots([
        missing,
        dataDir,
      ]);
      expect(count, 0);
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

      // 整树 rename 后仍是旧目录名；0.5.3 migrate() 会再改名为 app/iapp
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

    test('import recovers from incomplete marker and failed boot residue',
        () async {
      await Directory(path.join(legacyDir, 'hive_storage')).create(recursive: true);
      await File(path.join(legacyDir, 'hive_storage', 'real.txt'))
          .writeAsString('legacy');
      await File(path.join(legacyDir, 'migration_state.json')).writeAsString(
        jsonEncode({'version': '0.4.0'}),
      );

      // 模拟：上次导入中断后 Kernel 已在空目标写下 .hive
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

      // 逐项 MOVE 中断：hive_storage 已迁到新根，legacy 侧该目录已空/缺失部分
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

      // 救回 + 重导后：legacy 独有与 dataDir 独有都应在新根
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
      // 模拟：hive_storage 已从 legacy MOVE 走，legacy 不再有该目录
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

      // dest 已有成功拷贝项；bad/b.gguf 缺失；root.txt 大小不一致视为未成功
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
