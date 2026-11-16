import 'dart:io';

import 'package:agentos_runtime/agentos_runtime.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

const int _mb = 1024 * 1024;

void main() {
  group('MigrationService.parseDfAvailableBytes', () {
    test('解析 macOS `df -Pk` 输出，挂载点含空格', () {
      const out = 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
          '/dev/disk5s1 976490576 12345678 964144898 2% /Volumes/My Disk\n';
      expect(MigrationService.parseDfAvailableBytes(out), 964144898 * 1024);
    });

    test('解析 macOS `df -k` 输出（多出 iused / ifree 列）', () {
      const out =
          'Filesystem      1024-blocks     Used Available Capacity iused      ifree %iused  Mounted on\n'
          '/dev/disk3s1s1    971350180 13433128 412928072     4%  486809 4129280720    0%   /\n';
      expect(MigrationService.parseDfAvailableBytes(out), 412928072 * 1024);
    });

    test('文件系统名含空格', () {
      const out = 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
          'map auto_home 0 0 0 100% /System/Volumes/Data/home\n';
      expect(MigrationService.parseDfAvailableBytes(out), 0);
    });

    test('无法解析时返回 null', () {
      expect(MigrationService.parseDfAvailableBytes(''), isNull);
      expect(MigrationService.parseDfAvailableBytes('df: /nope: No such file'), isNull);
    });
  });

  group('MigrationService.isNoSpaceError', () {
    test('识别 ENOSPC（日志中的真实报错形态）', () {
      final error = FileSystemException(
        'writeFrom failed',
        '/Volumes/Data/agentos-models/a.gguf',
        const OSError('No space left on device', 28),
      );
      expect(MigrationService.isNoSpaceError(error), isTrue);
    });

    test('其他文件系统错误与非文件系统错误不算空间不足', () {
      expect(
        MigrationService.isNoSpaceError(
          FileSystemException('open failed', '/x', const OSError('Permission denied', 13)),
        ),
        isFalse,
      );
      expect(MigrationService.isNoSpaceError(FileSystemException('no os error')), isFalse);
      expect(MigrationService.isNoSpaceError(StateError('boom')), isFalse);
    });
  });

  group('MigrationService.queryAvailableDiskSpace', () {
    test('能查询到临时目录所在磁盘的剩余空间', () async {
      final available =
          await MigrationService.queryAvailableDiskSpace(Directory.systemTemp.path);
      expect(available, isNotNull);
      expect(available, greaterThan(0));
    }, skip: Platform.isWindows ? 'Windows 依赖 PowerShell，这里不覆盖' : false);
  });

  group('MigrationService 迁移流程', () {
    late Directory tmp;
    late Directory source;
    late Directory target;
    final service = MigrationService.instance;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('migration_service_test_');
      source = await Directory(path.join(tmp.path, 'source')).create();
      target = Directory(path.join(tmp.path, 'target'));
      service.statePathOverride = path.join(tmp.path, 'state', 'migration_state.json');
    });

    tearDown(() async {
      service.statePathOverride = null;
      service.diskSpaceProvider = MigrationService.queryAvailableDiskSpace;
      await tmp.delete(recursive: true);
    });

    Future<File> writeFile(Directory dir, String name, int bytes) async {
      final file = File(path.join(dir.path, name));
      await file.writeAsBytes(List<int>.filled(bytes, 7));
      return file;
    }

    Future<PreMigrationCheckResult> runPreCheck() => service.preCheck(
          sourceDir: source.path,
          targetDir: target.path,
          hasActiveDownloads: false,
          hasRunningModels: false,
        );

    test('预检：目标磁盘剩余空间不足时拒绝迁移并给出所需 / 剩余空间', () async {
      await writeFile(source, 'a.gguf', 4 * _mb);
      service.diskSpaceProvider = (_) async => 100 * _mb;

      final result = await runPreCheck();

      expect(result.success, isFalse);
      expect(result.errorKey, 'migrationInsufficientSpace');
      expect(result.errorParams.keys, containsAll(<String>['needed', 'available']));
      expect(result.errorParams['available'], '100.0 MB');
    });

    test('预检：剩余空间充足时通过', () async {
      await writeFile(source, 'a.gguf', 4 * _mb);
      service.diskSpaceProvider = (_) async => 1024 * 1024 * _mb;

      expect((await runPreCheck()).success, isTrue);
    });

    test('预检：查询不到剩余空间时不拦截（退化为复制中捕获）', () async {
      await writeFile(source, 'a.gguf', 4 * _mb);
      service.diskSpaceProvider = (_) async => null;

      expect((await runPreCheck()).success, isTrue);
    });

    test('预检：目标目录中将被覆盖的同名文件可复用空间', () async {
      await writeFile(source, 'a.gguf', 4 * _mb);
      // Exactly equal to the margin: without same-named files 4MB + 256MB is needed, which is not enough; with same-named files only 256MB is needed, which is enough
      service.diskSpaceProvider = (_) async => 256 * _mb;
      expect((await runPreCheck()).errorKey, 'migrationInsufficientSpace');

      await target.create();
      await writeFile(target, 'a.gguf', 4 * _mb);
      expect((await runPreCheck()).success, isTrue);
    });

    test('迁移成功：文件完整复制（含跨多个读写块的大文件），源文件被清理且无失败记录', () async {
      // 33MB + trailing data that does not fill a block, covering the "multiple blocks + a partial last block" case
      await writeFile(source, 'big.gguf', 33 * _mb + 123);
      await writeFile(source, 'small.gguf', 1024);
      // These files should not be migrated
      await writeFile(source, '.DS_Store', 10);
      await writeFile(source, '._big.gguf', 10);

      final copiedBytes = <int>[];
      final sub = service.progressStream
          .where((p) => p.phase == MigrationPhase.copying)
          .listen((p) => copiedBytes.add(p.copiedBytes));

      final ok = await service.migrate(sourceDir: source.path, targetDir: target.path);
      await sub.cancel();

      expect(ok, isTrue);
      expect(service.lastFailure, isNull);
      // Progress only increases and never decreases
      for (var i = 1; i < copiedBytes.length; i++) {
        expect(copiedBytes[i], greaterThanOrEqualTo(copiedBytes[i - 1]));
      }
      expect(await File(path.join(target.path, 'big.gguf')).length(), 33 * _mb + 123);
      expect(await File(path.join(target.path, 'small.gguf')).length(), 1024);
      expect(await File(path.join(target.path, '.DS_Store')).exists(), isFalse);
      expect(await File(path.join(source.path, 'big.gguf')).exists(), isFalse);
      expect(await File(path.join(source.path, 'small.gguf')).exists(), isFalse);
      expect(await service.checkPendingMigration(), isNull);
    });

    test('迁移失败（非空间问题）：回滚、源文件保持不变，并记录通用失败原因', () async {
      await writeFile(source, 'a.gguf', 1024);
      await writeFile(source, 'b.gguf', 1024);
      // Put a "directory" with the same name as b.gguf in the target directory, so that writing b.gguf is bound to fail
      await Directory(path.join(target.path, 'b.gguf')).create(recursive: true);

      final ok = await service.migrate(sourceDir: source.path, targetDir: target.path);

      expect(ok, isFalse);
      expect(service.lastFailure, isNotNull);
      expect(service.lastFailure!.errorKey, 'migrationFailedDesc');
      expect(service.lastFailure!.detail, contains('b.gguf'));
      // The already copied a.gguf is rolled back
      expect(await File(path.join(target.path, 'a.gguf')).exists(), isFalse);
      // The source files are intact
      expect(await File(path.join(source.path, 'a.gguf')).exists(), isTrue);
      expect(await File(path.join(source.path, 'b.gguf')).exists(), isTrue);
    });

    test('迁移中途取消：回滚且不留下不完整文件，源文件保持不变', () async {
      await writeFile(source, 'big1.gguf', 20 * _mb);
      await writeFile(source, 'big2.gguf', 20 * _mb);

      final sub = service.progressStream
          .where((p) => p.phase == MigrationPhase.copying && p.copiedBytes > 0)
          .listen((_) => service.cancelMigration());

      final ok = await service.migrate(sourceDir: source.path, targetDir: target.path);
      await sub.cancel();

      expect(ok, isFalse);
      expect(await target.list().toList(), isEmpty);
      expect(await File(path.join(source.path, 'big1.gguf')).length(), 20 * _mb);
      expect(await File(path.join(source.path, 'big2.gguf')).length(), 20 * _mb);
    });

    test('下一次迁移开始时会清空上一次的失败记录', () async {
      await writeFile(source, 'a.gguf', 1024);
      await Directory(path.join(target.path, 'a.gguf')).create(recursive: true);
      expect(await service.migrate(sourceDir: source.path, targetDir: target.path), isFalse);
      expect(service.lastFailure, isNotNull);

      final okTarget = Directory(path.join(tmp.path, 'target2'));
      expect(await service.migrate(sourceDir: source.path, targetDir: okTarget.path), isTrue);
      expect(service.lastFailure, isNull);
    });
  });
}
