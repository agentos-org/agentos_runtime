import 'dart:async';

import 'package:agentos_runtime/src/gateway/kernel_service_sync_coordinator.dart';
import 'package:test/test.dart';

void main() {
  group('KernelServiceSyncCoordinator', () {
    late List<Object> errors;

    KernelServiceSyncCoordinator coordinator(Future<bool> Function() sync) {
      return KernelServiceSyncCoordinator(
        sync: sync,
        onInfo: (_) {},
        onError: (_, error, _) => errors.add(error),
      );
    }

    setUp(() {
      errors = <Object>[];
    });

    test(
      'rapid stopped and running requests never synchronize concurrently',
      () async {
        final firstPass = Completer<void>();
        var calls = 0;
        var active = 0;
        var maxActive = 0;
        final subject = coordinator(() async {
          calls++;
          active++;
          maxActive = active > maxActive ? active : maxActive;
          if (calls == 1) await firstPass.future;
          active--;
          return true;
        });

        final stopped = subject.requestSync('stopped');
        final running = subject.requestSync('running');
        expect(calls, 1);
        expect(maxActive, 1);

        firstPass.complete();
        await Future.wait([stopped, running]);

        expect(calls, 2);
        expect(maxActive, 1);
        expect(errors, isEmpty);
      },
    );

    test('an event during a pass causes a second latest-state pass', () async {
      final firstPass = Completer<void>();
      var calls = 0;
      var state = 'stopped';
      final observedStates = <String>[];
      final subject = coordinator(() async {
        calls++;
        observedStates.add(state);
        if (calls == 1) await firstPass.future;
        return true;
      });

      final drained = subject.requestSync('stopped');
      state = 'running';
      subject.requestSync('running');
      firstPass.complete();
      await drained;

      expect(observedStates, ['stopped', 'running']);
    });

    test('an older snapshot cannot overwrite a newer model state', () async {
      final firstPass = Completer<void>();
      var calls = 0;
      var locatorModel = 'local-embedding@localhost:52030';
      String? kernelModel;
      final subject = coordinator(() async {
        calls++;
        final snapshot = locatorModel;
        if (calls == 1) await firstPass.future;
        kernelModel = snapshot;
        return true;
      });

      final drained = subject.requestSync('local running');
      locatorModel = 'remote-embedding@https://embedding.example';
      subject.requestSync('local stopped + remote enabled');
      firstPass.complete();
      await drained;

      expect(kernelModel, 'remote-embedding@https://embedding.example');
      expect(calls, 2);
    });

    test('a failure does not block a later synchronization', () async {
      var calls = 0;
      final subject = coordinator(() async {
        calls++;
        if (calls == 1) throw StateError('first pass failed');
        return true;
      });

      await subject.requestSync('first');
      await subject.requestSync('second');

      expect(calls, 2);
      expect(errors, hasLength(1));
      expect(errors.single, isA<StateError>());
    });

    test('close drops pending work and ignores later requests', () async {
      final firstPass = Completer<void>();
      var calls = 0;
      final subject = coordinator(() async {
        calls++;
        await firstPass.future;
        return true;
      });

      subject.requestSync('running');
      subject.requestSync('stopped');
      final closed = subject.close();
      firstPass.complete();
      await closed;
      await subject.requestSync('after dispose');

      expect(calls, 1);
      expect(errors, isEmpty);
    });
  });
}
