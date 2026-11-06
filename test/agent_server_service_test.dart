import 'dart:io';

import 'package:agentos_runtime/src/supervisor/services/agent_server_service.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  group('AgentServerService.resolveBinaryFromCandidates', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('agent-server-lookup-test-');
    });

    tearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    Future<String> createBundleBinary(
      String name, {
      required bool withLib,
    }) async {
      final bundleDir = path.join(root.path, name, 'bundle');
      final binary = File(path.join(bundleDir, 'bin', 'server.exe'));
      await binary.create(recursive: true);
      if (withLib) {
        await Directory(path.join(bundleDir, 'lib')).create(recursive: true);
      }
      return path.normalize(binary.path);
    }

    test(
      'accepts a bundle/bin binary that has no sibling lib directory',
      () async {
        final binary = await createBundleBinary('lite', withLib: false);

        final resolved = await AgentServerService.resolveBinaryFromCandidates([
          binary,
        ]);

        expect(resolved, binary);
      },
    );

    test(
      'keeps candidate priority instead of preferring bundles with lib',
      () async {
        final preferred = await createBundleBinary('packaged', withLib: false);
        final stale = await createBundleBinary('stale', withLib: true);

        final resolved = await AgentServerService.resolveBinaryFromCandidates([
          path.join(root.path, 'missing', 'bundle', 'bin', 'server.exe'),
          preferred,
          stale,
        ]);

        expect(resolved, preferred);
      },
    );

    test('returns null when no candidate exists', () async {
      final resolved = await AgentServerService.resolveBinaryFromCandidates([
        path.join(root.path, 'missing', 'bundle', 'bin', 'server.exe'),
      ]);

      expect(resolved, isNull);
    });
  });
}
