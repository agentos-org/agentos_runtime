import 'dart:io';

import 'package:agentos_runtime/src/supervisor/services/service_log_file.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late String logDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('service-log-file-test-');
    logDir = path.join(root.path, 'logs', 'harness_server');
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('creates the folder and writes tagged lines to a dated file', () async {
    final now = DateTime(2026, 12, 8, 11, 5, 7, 42);
    final log = ServiceLogFile(
      directory: logDir,
      name: 'harness_server',
      clock: () => now,
    );

    await log.open();
    log.writeLine('Harness host listening on 127.0.0.1:9538');
    log.writeLine('ToolKit is unavailable', stream: 'stderr');
    log.writeLine('Starting', stream: 'host');
    await log.close();

    final file = File(path.join(logDir, 'harness_server_2026-12-08.log'));
    expect(await file.exists(), isTrue);
    expect(log.currentFilePath, file.path);
    expect(await file.readAsLines(), [
      '[11:05:07.042] [stdout] Harness host listening on 127.0.0.1:9538',
      '[11:05:07.042] [stderr] ToolKit is unavailable',
      '[11:05:07.042] [host] Starting',
    ]);
  });

  test('appends to the existing file of the same day', () async {
    final now = DateTime(2026, 12, 8, 9);
    Future<void> writeOnce(String line) async {
      final log = ServiceLogFile(
        directory: logDir,
        name: 'harness_server',
        clock: () => now,
      );
      await log.open();
      log.writeLine(line);
      await log.close();
    }

    await writeOnce('first run');
    await writeOnce('second run');

    final lines = await File(path.join(logDir, 'harness_server_2026-12-08.log'))
        .readAsLines();
    expect(lines, [
      '[09:00:00.000] [stdout] first run',
      '[09:00:00.000] [stdout] second run',
    ]);
  });

  test('rolls over to a new file when the date changes', () async {
    var now = DateTime(2026, 12, 8, 23, 59, 59);
    final log = ServiceLogFile(
      directory: logDir,
      name: 'harness_server',
      clock: () => now,
    );
    await log.open();
    log.writeLine('before midnight');
    now = DateTime(2026, 12, 9, 0, 0, 1);
    log.writeLine('after midnight');
    await log.close();

    expect(
      await File(path.join(logDir, 'harness_server_2026-12-08.log'))
          .readAsLines(),
      ['[23:59:59.000] [stdout] before midnight'],
    );
    expect(
      await File(path.join(logDir, 'harness_server_2026-12-09.log'))
          .readAsLines(),
      ['[00:00:01.000] [stdout] after midnight'],
    );
  });

  test('removes expired logs of the same service and nothing else', () async {
    await Directory(logDir).create(recursive: true);
    final expired = File(path.join(logDir, 'harness_server_2026-10-01.log'));
    final kept = File(path.join(logDir, 'harness_server_2026-11-20.log'));
    final foreign = File(path.join(logDir, 'agent_server_2026-10-01.log'));
    final unrelated = File(path.join(logDir, 'notes.txt'));
    for (final file in [expired, kept, foreign, unrelated]) {
      await file.writeAsString('x');
    }

    final log = ServiceLogFile(
      directory: logDir,
      name: 'harness_server',
      retentionDays: 30,
      clock: () => DateTime(2026, 12, 8, 12),
    );
    await log.open();
    await log.close();

    expect(await expired.exists(), isFalse);
    expect(await kept.exists(), isTrue);
    expect(await foreign.exists(), isTrue);
    expect(await unrelated.exists(), isTrue);
  });

  test(
    'ignores lines before open and after close; close is idempotent',
    () async {
      final log = ServiceLogFile(
        directory: logDir,
        name: 'harness_server',
        clock: () => DateTime(2026, 12, 8, 10),
      );
      log.writeLine('too early');
      expect(log.isOpen, isFalse);

      await log.open();
      expect(log.isOpen, isTrue);
      log.writeLine('kept');
      await log.close();
      await log.close();
      log.writeLine('too late');
      expect(log.isOpen, isFalse);

      expect(
        await File(path.join(logDir, 'harness_server_2026-12-08.log'))
            .readAsLines(),
        ['[10:00:00.000] [stdout] kept'],
      );
    },
  );

  test('recreates a missing folder when a new day starts', () async {
    var now = DateTime(2026, 12, 8, 23, 59);
    final log = ServiceLogFile(
      directory: logDir,
      name: 'harness_server',
      clock: () => now,
    );
    await log.open();
    log.writeLine('one');

    // The folder disappears while the host is running; the next rollover
    // must recreate it instead of failing.
    await Directory(logDir).delete(recursive: true);
    now = DateTime(2026, 12, 9, 0, 1);
    log.writeLine('two');
    await log.close();

    expect(
      await File(path.join(logDir, 'harness_server_2026-12-09.log'))
          .readAsLines(),
      ['[00:01:00.000] [stdout] two'],
    );
  });
}
