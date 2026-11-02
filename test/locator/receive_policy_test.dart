import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/apps/app_catalog_provider.dart';
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:test/test.dart';

/// 接收策略由定位器持有：宿主常在附近传输服务创建之前就设置策略
/// （BootController 先 setReceivePolicy，再 setNearbyTransferEnabled），
/// 这时服务还不存在，策略不能被丢弃，否则会退回"自动接收"。
void main() {
  late RuntimeServiceLocator locator;

  setUp(() {
    locator = RuntimeServiceLocator(appCatalog: const EmptyAppCatalog());
  });

  tearDown(() => locator.dispose());

  test('defaults to autoAccept when nothing was configured', () {
    expect(locator.getReceivePolicy(), FileReceivePolicy.autoAccept);
    expect(
      locator.getReceivePolicy(bundleId: 'com.example.app'),
      FileReceivePolicy.autoAccept,
    );
  });

  test('policy set before the nearby services exist is kept', () {
    expect(locator.nearbyTransferEnabled, isFalse);

    locator.setReceivePolicy(FileReceivePolicy.requireConfirm);

    expect(locator.getReceivePolicy(), FileReceivePolicy.requireConfirm);
  });

  test('policy can be switched back and forth without a running service', () {
    locator.setReceivePolicy(FileReceivePolicy.requireConfirm);
    locator.setReceivePolicy(FileReceivePolicy.autoAccept);
    expect(locator.getReceivePolicy(), FileReceivePolicy.autoAccept);

    locator.setReceivePolicy(FileReceivePolicy.requireConfirm);
    expect(locator.getReceivePolicy(), FileReceivePolicy.requireConfirm);
  });

  test('per-bundle policy overrides the default and falls back to it', () {
    locator.setReceivePolicy(FileReceivePolicy.requireConfirm);
    locator.setReceivePolicy(
      FileReceivePolicy.autoAccept,
      bundleId: 'com.example.trusted',
    );

    expect(
      locator.getReceivePolicy(bundleId: 'com.example.trusted'),
      FileReceivePolicy.autoAccept,
    );
    expect(
      locator.getReceivePolicy(bundleId: 'com.example.other'),
      FileReceivePolicy.requireConfirm,
    );
    expect(locator.getReceivePolicy(), FileReceivePolicy.requireConfirm);
  });

  test('transfer event streams exist (and can be subscribed) before start', () {
    // 订阅者在附近传输启动前就拿到流，服务重建后订阅依旧有效。
    final progress = locator.fileTransferProgressStream;
    final pending = locator.pendingTransferRequestStream;
    final pairing = locator.pairingRequestStream;

    expect(progress, isNotNull);
    expect(pending, isNotNull);
    expect(pairing, isNotNull);

    final subs = [
      progress!.listen((_) {}),
      pending!.listen((_) {}),
      pairing!.listen((_) {}),
      locator.incomingTransferStream.listen((_) {}),
    ];
    for (final sub in subs) {
      sub.cancel();
    }
  });
}
