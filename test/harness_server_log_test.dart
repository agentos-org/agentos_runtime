import 'dart:io';

import 'package:agentos_runtime/src/host/runtime_events.dart';
import 'package:agentos_runtime/src/host/runtime_host.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/supervisor/services/harness_server_service.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

final class _Host implements RuntimeHost {
  _Host(this.dataDir, this.bundleRoot, this.logRoot);
  @override
  final String dataDir;
  final String bundleRoot;
  final String logRoot;
  @override
  List<String> get binSearchPaths => [bundleRoot];
  @override
  RuntimeProfile get profile => RuntimeProfile.desktop;
  @override
  String? serviceLogDir(String name) => path.join(logRoot, name);
  @override
  Future<String> loadAsset(String key) => throw UnimplementedError();
  @override
  void notify(RuntimeNotification notification) {}
}

String _todayStamp() {
  final now = DateTime.now();
  return '${now.year.toString().padLeft(4, '0')}-'
      '${now.month.toString().padLeft(2, '0')}-'
      '${now.day.toString().padLeft(2, '0')}';
}

void main() {
  late Directory root;
  late String logDir;
  final service = HarnessServerService.instance;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('harness-log-test-');
    final version = Platform.version.toLowerCase();
    final arch = version.contains('arm64') || version.contains('aarch64')
        ? 'arm64'
        : 'x64';
    final platform = '${Platform.isMacOS ? 'darwin' : 'linux'}-$arch';
    final bundle = path.join(
      root.path,
      'bin',
      'harness_server',
      platform,
      'bundle',
    );
    await Directory(path.join(bundle, 'bin')).create(recursive: true);
    await Directory(path.join(bundle, 'lib')).create(recursive: true);
    final script = File(path.join(bundle, 'bin', 'server'));
    // A stand-in sidecar: prints on both streams (including a UTF-8 line and
    // an indented stack-trace style line), then answers /healthz.
    await script.writeAsString(r'''#!/usr/bin/env python3
import http.server, os, sys
print('hello from harness stdout', flush=True)
sys.stdout.buffer.write('中文日志 line\n'.encode('utf-8')); sys.stdout.buffer.flush()
print('hello from harness stderr', file=sys.stderr, flush=True)
print('    at indented.frame()', file=sys.stderr, flush=True)
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
 def log_message(self, *args): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(os.environ['HARNESS_PORT'])), Handler).serve_forever()
''');
    final chmod = await Process.run('chmod', ['u+x', script.path]);
    expect(chmod.exitCode, 0);
    logDir = path.join(root.path, 'logs');
    RuntimeEnv.bind(
      _Host(path.join(root.path, 'data'), path.join(root.path, 'bin'), logDir),
    );
    await HiveStorage.init(path.join(root.path, 'data'));
  });

  tearDownAll(() async {
    await service.dispose();
    await HiveStorage.close();
    await root.delete(recursive: true);
  });

  Future<int> freePort() async {
    final socket = await ServerSocket.bind('127.0.0.1', 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  File logFile() => File(
    path.join(
      logDir,
      HarnessServerService.logName,
      '${HarnessServerService.logName}_${_todayStamp()}.log',
    ),
  );

  test(
    'sidecar output and lifecycle land in the harness_server log folder',
    () async {
      final result = await service.startServer(
        port: await freePort(),
        gatewayPort: 8888,
        toolkitEnabled: false,
      );
      expect(result.success, isTrue, reason: result.error);
      await service.stopServer();

      final file = logFile();
      expect(
        await file.exists(),
        isTrue,
        reason: 'expected ${file.path} to exist',
      );
      final text = await file.readAsString();
      expect(text, contains('[stdout] hello from harness stdout'));
      expect(text, contains('[stdout] 中文日志 line'));
      expect(text, contains('[stderr] hello from harness stderr'));
      // Indentation of stack-trace style lines is preserved.
      expect(text, contains('[stderr]     at indented.frame()'));
      expect(text, contains('[host] Starting Harness server (pid='));
      expect(text, contains('[host] Harness server is ready (pid='));
      expect(text, contains('[host] Harness server exited with code'));
      // Order: start, then output, then ready, then exit.
      expect(
        text.indexOf('[host] Starting Harness server'),
        lessThan(text.indexOf('[host] Harness server is ready')),
      );
      expect(
        text.indexOf('[host] Harness server is ready'),
        lessThan(text.indexOf('[host] Harness server exited')),
      );
      // No secrets: the bearer token never appears in the file.
      expect(text, isNot(contains(service.internalBearerToken)));
    },
    skip: Platform.isWindows ? 'Test fixture uses a Unix executable' : false,
  );

  test('a startup failure is written to the log as well', () async {
    final occupied = await ServerSocket.bind('127.0.0.1', 0);
    try {
      final before = await logFile().exists()
          ? await logFile().readAsString()
          : '';
      final result = await service.startServer(
        port: occupied.port,
        gatewayPort: 8888,
        toolkitEnabled: false,
      );
      expect(result.success, isFalse);
      final text = await logFile().readAsString();
      final added = text.substring(before.length);
      expect(
        added,
        contains(
          '[host] Harness server failed to start: '
          'Harness server port ${occupied.port} is already in use',
        ),
      );
    } finally {
      await occupied.close();
    }
  }, skip: Platform.isWindows ? 'Test fixture uses a Unix executable' : false);
}
