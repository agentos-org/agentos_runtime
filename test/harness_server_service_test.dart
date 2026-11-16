import 'dart:convert';
import 'dart:io';

import 'package:agentos_runtime/src/host/runtime_host.dart';
import 'package:agentos_runtime/src/host/runtime_events.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/supervisor/process_registry.dart';
import 'package:agentos_runtime/src/supervisor/services/harness_server_service.dart';
import 'package:test/test.dart';

class _HarnessTestHost implements RuntimeHost {
  _HarnessTestHost(this.dataDir, this.bundleRoot);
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
  test('Harness process ownership survives registry serialization', () {
    final record = ProcessRecord(
      pid: 123,
      port: 9538,
      processType: ProcessType.harnessServer,
      startTime: DateTime.utc(2026, 10, 27),
      appInstanceId: 'previous-host',
    );
    final restored = ProcessRecord.fromJson(record.toJson());
    expect(restored.processType, ProcessType.harnessServer);
    expect(restored.appInstanceId, 'previous-host');
    expect(restored.pid, 123);
  });

  final bundleRoot = Platform.environment['AGENTOS_HARNESS_TEST_BUNDLE_ROOT'];
  group(
    'built Harness sidecar',
    () {
      late Directory data;
      final service = HarnessServerService.instance;
      setUpAll(() async {
        data = await Directory.systemTemp.createTemp('harness-lifecycle-test-');
        RuntimeEnv.bind(_HarnessTestHost(data.path, bundleRoot!));
        await HiveStorage.init(data.path);
      });
      tearDownAll(() async {
        await service.dispose();
        await HiveStorage.close();
        await data.delete(recursive: true);
      });

      Future<void> start() async {
        final socket = await ServerSocket.bind('127.0.0.1', 0);
        final port = socket.port;
        await socket.close();
        final result = await service.startServer(
          port: port,
          gatewayPort: 8888,
          toolkitEnabled: false,
          agentosBearerToken: 'sk-internal-test-toolkit-credential',
        );
        expect(result.success, isTrue, reason: result.error);
      }

      test('owned process authenticates workspace registration and is removed on stop', () async {
        await start();
        final childPid = service.pid!;
        final records = ProcessRegistry.instance.getCurrentInstanceRecords();
        expect(
          records.any(
            (record) =>
                record.pid == childPid &&
                record.processType == ProcessType.harnessServer,
          ),
          isTrue,
        );
        expect(
          HiveStorage.processRegistryBox.values.any(
            (raw) => jsonDecode(raw)['pid'] == childPid,
          ),
          isTrue,
        );
        expect(await service.healthCheck(), isTrue);
        if (Platform.isLinux) {
          final environment = await File('/proc/$childPid/environ')
              .readAsString();
          expect(environment.contains(service.internalBearerToken), isFalse);
          expect(
            environment.contains('sk-internal-test-toolkit-credential'),
            isFalse,
          );
        } else if (Platform.isMacOS) {
          final result = await Process.run('ps', [
            'eww',
            '-p',
            '$childPid',
            '-o',
            'command=',
          ]);
          expect(result.exitCode, 0);
          final environment = result.stdout.toString();
          expect(environment.contains(service.internalBearerToken), isFalse);
          expect(
            environment.contains('sk-internal-test-toolkit-credential'),
            isFalse,
          );
        }
        final client = HttpClient();
        try {
          final denied = await client.postUrl(
            Uri.parse('${service.apiBaseUrl}/v1/workspaces'),
          );
          denied.headers.contentType = ContentType.json;
          denied.write(jsonEncode({'rootPath': data.path}));
          final deniedResponse = await denied.close();
          expect(deniedResponse.statusCode, 401);
          await deniedResponse.drain<void>();
          final accepted = await client.postUrl(
            Uri.parse('${service.apiBaseUrl}/v1/workspaces'),
          );
          accepted.headers.contentType = ContentType.json;
          accepted.headers.set(
            'authorization',
            'Bearer ${service.internalBearerToken}',
          );
          accepted.write(jsonEncode({'rootPath': data.path}));
          final response = await accepted.close();
          expect(response.statusCode, 201);
          final body =
              jsonDecode(await utf8.decoder.bind(response).join()) as Map;
          expect(body['workspace'], isA<Map>());
        } finally {
          client.close(force: true);
          await service.stopServer();
        }
        expect(
          ProcessRegistry.instance.getCurrentInstanceRecords().any(
            (record) => record.pid == childPid,
          ),
          isFalse,
        );
        expect(
          HiveStorage.processRegistryBox.values.any(
            (raw) => jsonDecode(raw)['pid'] == childPid,
          ),
          isFalse,
        );
      });

      test(
        'unexpected sidecar exit removes its persisted process record',
        () async {
          await start();
          final childPid = service.pid!;
          final stopped = service.statusStream.firstWhere(
            (event) => event.state == HarnessServerState.stopped,
          );
          Process.killPid(childPid, ProcessSignal.sigkill);
          await stopped.timeout(const Duration(seconds: 10));
          expect(
            ProcessRegistry.instance.getCurrentInstanceRecords().any(
              (record) => record.pid == childPid,
            ),
            isFalse,
          );
          expect(
            HiveStorage.processRegistryBox.values.any(
              (raw) => jsonDecode(raw)['pid'] == childPid,
            ),
            isFalse,
          );
        },
      );

      test(
        'pipe delivers the private Toolkit credential to the built Harness',
        () async {
          const toolkitToken = 'sk-internal-test-toolkit-credential';
          final gateway = await HttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final observed = <String?>[];
          gateway.listen((request) async {
            observed.add(request.headers.value('authorization'));
            request.response.headers.contentType = ContentType.json;
            request.response.write('[]');
            await request.response.close();
          });
          final socket = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final port = socket.port;
          await socket.close();
          try {
            final result = await service.startServer(
              port: port,
              gatewayPort: gateway.port,
              agentosBearerToken: toolkitToken,
            );
            expect(result.success, isTrue, reason: result.error);
            expect(observed, contains('Bearer $toolkitToken'));
          } finally {
            await service.stopServer();
            await gateway.close(force: true);
          }
        },
      );

      test(
        'rejects an old Harness that ignores the private credential',
        () async {
          final fakeRoot = await Directory.systemTemp.createTemp(
            'legacy-harness-',
          );
          final os = Platform.isMacOS ? 'darwin' : 'linux';
          final arch = Platform.version.toLowerCase().contains('arm64')
              ? 'arm64'
              : 'x64';
          final bundle = Directory(
            '${fakeRoot.path}/harness_server/$os-$arch/bundle',
          );
          final bin = Directory('${bundle.path}/bin');
          await bin.create(recursive: true);
          await Directory('${bundle.path}/lib').create();
          final script = File('${bin.path}/server');
          await script.writeAsString('''#!${Platform.resolvedExecutable}
import 'dart:io';
Future<void> main() async {
  final server = await HttpServer.bind('127.0.0.1', int.parse(Platform.environment['HARNESS_PORT']!));
  await for (final request in server) {
    request.response.headers.contentType = ContentType.json;
    request.response.write('[]');
    await request.response.close();
  }
}
''');
          await Process.run('chmod', ['+x', script.path]);
          RuntimeEnv.bind(_HarnessTestHost(data.path, fakeRoot.path));
          final socket = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final port = socket.port;
          await socket.close();
          try {
            final result = await service.startServer(
              port: port,
              gatewayPort: 8888,
              toolkitEnabled: false,
            );
            expect(result.success, isFalse);
            expect(service.isRunning, isFalse);
          } finally {
            await service.stopServer();
            RuntimeEnv.bind(_HarnessTestHost(data.path, bundleRoot!));
            await fakeRoot.delete(recursive: true);
          }
        },
        skip: Platform.isWindows
            ? 'The fixture uses a Unix executable script'
            : false,
      );

      test(
        'shared Harness starts with pipe credentials and protects the remote listener',
        () async {
          await start();
          expect(
            await File('${data.path}/harness/local-bearer.key').exists(),
            isFalse,
          );
          final socketPath = Platform.environment['HARNESS_REMOTE_SOCKET']!;
          expect(
            await FileSystemEntity.type(socketPath),
            FileSystemEntityType.unixDomainSock,
          );
          final client = HttpClient();
          try {
            final remotePort = Platform.environment['HARNESS_REMOTE_PORT']!;
            final request = await client.getUrl(
              Uri.parse('http://127.0.0.1:$remotePort/v1/threads'),
            );
            final response = await request.close();
            expect(response.statusCode, HttpStatus.unauthorized);
            await response.drain<void>();
          } finally {
            client.close(force: true);
            await service.stopServer();
          }
        },
        skip: Platform.environment['HARNESS_REMOTE_PORT'] == null
            ? 'Set up remote Harness test keys and socket to exercise shared mode'
            : false,
      );
    },
    skip: bundleRoot == null
        ? 'Set AGENTOS_HARNESS_TEST_BUNDLE_ROOT to a built Harness bundle root'
        : false,
  );
}
