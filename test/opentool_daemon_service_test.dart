import 'dart:io';

import 'package:agentos_runtime/src/supervisor/services/opentool_daemon_service.dart';
import 'package:test/test.dart';

void main() {
  test(
    'dispose waits for the final stopped status before closing its stream',
    () async {
      final service = OpentoolDaemonService.instance;
      ServerSocket probe;
      try {
        probe = await ServerSocket.bind('127.0.0.1', service.currentPort);
      } on SocketException {
        markTestSkipped(
          'Opentool daemon port ${service.currentPort} is already in use',
        );
        return;
      }
      await probe.close();

      final statuses = <OpentoolDaemonStatus>[];
      final subscription = service.statusStream.listen(statuses.add);
      final disposeFuture = service.dispose();
      expect(identical(disposeFuture, service.dispose()), isTrue);
      await disposeFuture;

      expect(statuses, isNotEmpty);
      expect(statuses.last.state, OpentoolDaemonState.stopped);
      await expectLater(service.statusStream.toList(), completion(isEmpty));
      await service.stopDaemon();
      await subscription.cancel();
    },
  );
}
