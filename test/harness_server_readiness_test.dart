import 'dart:io';

import 'package:agentos_runtime/src/host/runtime_events.dart';
import 'package:agentos_runtime/src/host/runtime_host.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/supervisor/services/harness_server_service.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

final class _Host implements RuntimeHost {
  _Host(this.dataDir, this.bundleRoot);
  @override
  final String dataDir;
  final String bundleRoot;
  @override
  List<String> get binSearchPaths => [bundleRoot];
  @override
  RuntimeProfile get profile => RuntimeProfile.desktop;
  @override
  String? serviceLogDir(String name) => null;
  @override
  Future<String> loadAsset(String key) => throw UnimplementedError();
  @override
  void notify(RuntimeNotification notification) {}
}

void main() {
  test(
    'startup readiness does not wait for the full conversation list',
    () async {
      final root = await Directory.systemTemp.createTemp('harness-readiness-');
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
      await script.writeAsString(r'''#!/usr/bin/env python3
import http.server, os, time
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  if self.path == '/v1/threads': time.sleep(10)
  self.send_response(200); self.end_headers(); self.wfile.write(b'{"status":"ok"}')
 def log_message(self, *args): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(os.environ['HARNESS_PORT'])), Handler).serve_forever()
''');
      final chmod = await Process.run('chmod', ['u+x', script.path]);
      expect(chmod.exitCode, 0);
      RuntimeEnv.bind(
        _Host(path.join(root.path, 'data'), path.join(root.path, 'bin')),
      );
      await HiveStorage.init(path.join(root.path, 'data'));
      final service = HarnessServerService.instance;
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      final port = socket.port;
      await socket.close();
      try {
        final result = await service
            .startServer(port: port, gatewayPort: 8888)
            .timeout(const Duration(seconds: 6));
        expect(result.success, isTrue, reason: result.error);
        expect(service.isRunning, isTrue);
      } finally {
        await service.dispose();
        await HiveStorage.close();
        await root.delete(recursive: true);
      }
    },
    skip: Platform.isWindows ? 'Test fixture uses a Unix executable' : false,
  );
}
