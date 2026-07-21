import 'dart:async';

import 'package:agentos_runtime/src/gateway/kernel_service_sync_coordinator.dart';
import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:agentos_runtime/src/model/model_store.dart';
import 'package:agentos_runtime/src/storage/model_records.dart';
import 'package:test/test.dart';

void main() {
  test(
    'remote model enable and disable events request Kernel synchronization',
    () async {
      var syncCalls = 0;
      final coordinator = KernelServiceSyncCoordinator(
        sync: () async {
          syncCalls++;
          return true;
        },
        onInfo: (_) {},
        onError: (_, _, _) {},
      );
      final eventDrained = Completer<void>();
      var events = 0;
      final subscription = ModelStore.instance.remoteModelsChanged.listen((_) {
        events++;
        coordinator.requestSync('remote models').then((_) {
          if (events == 3 && !eventDrained.isCompleted) eventDrained.complete();
        });
      });
      addTearDown(() async {
        await subscription.cancel();
        await coordinator.close();
      });

      const model = RemoteModelRecord(
        id: 'coordinator-test-embedding',
        name: 'remote-embedding',
        task: ModelTask.embedding,
        baseUrl: 'https://embedding.example',
        isDisabled: false,
      );

      await ModelStore.instance.setCustomRemoteModels(const [model]);
      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(model.id),
        isTrue,
      );
      expect(ModelStore.instance.customRemoteModels.single.isDisabled, isTrue);
      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(model.id),
        isTrue,
      );
      await eventDrained.future;

      expect(events, 3);
      expect(syncCalls, greaterThanOrEqualTo(1));
      expect(ModelStore.instance.customRemoteModels.single.isDisabled, isFalse);
    },
  );
}
