import 'dart:async';
import 'dart:convert';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/nearby/peer_discovery_service.dart';
import 'package:test/test.dart';

/// Construct a discovery announcement packet.
List<int> _announce({
  String fingerprint = 'peer-fingerprint',
  String alias = 'ubuntu-linux-2404',
  List<String>? addresses,
  String type = 'announce',
}) {
  return utf8.encode(
    jsonEncode({
      'type': type,
      'fingerprint': fingerprint,
      'alias': alias,
      'deviceModel': alias,
      'deviceType': 'desktop',
      'port': 53417,
      'protocol': 'https',
      'version': '2.1',
      if (addresses != null) 'addresses': addresses,
    }),
  );
}

void main() {
  // The Mac's LAN address and the Parallels shared network (bridge100) address.
  const macLan = '192.168.201.87';
  const macBridge = '10.211.55.2';
  const vmAddress = '10.211.55.5';

  late PeerDiscoveryService service;
  late List<PeerDeviceEvent> events;
  late StreamSubscription<PeerDeviceEvent> subscription;

  setUp(() {
    service = PeerDiscoveryService(
      deviceFingerprint: 'self-fingerprint',
      deviceDisplayName: 'zm.local',
      initialLocalAddresses: {macLan, macBridge, '127.0.0.1', '169.254.1.2'},
    );
    events = [];
    subscription = service.peerEventStream.listen(events.add);
  });

  tearDown(() async {
    await subscription.cancel();
    service.dispose();
  });

  group('来源地址校验', () {
    test('接收来自其它主机的通告并把来源地址作为对端地址', () async {
      service.handleAnnouncePacket(_announce(), vmAddress);
      await Future<void>.delayed(Duration.zero);

      expect(service.discoveredPeers, hasLength(1));
      final peer = service.discoveredPeers.single;
      expect(peer.deviceId, 'peer-fingerprint');
      expect(peer.host, vmAddress);
      expect(peer.port, 53417);
      expect(events.single.type, PeerDeviceEventType.joined);
    });

    test('忽略本机自己的指纹', () {
      service.handleAnnouncePacket(
        _announce(fingerprint: 'self-fingerprint'),
        vmAddress,
      );
      expect(service.discoveredPeers, isEmpty);
    });

    test('来源是本机地址的通告被丢弃（虚拟机组播被 NAT 伪装成宿主机地址）', () {
      // Parallels forwards the VM's multicast to the LAN, and the source is rewritten to the Mac's en0 address.
      service.handleAnnouncePacket(_announce(), macLan);
      expect(service.discoveredPeers, isEmpty);

      // It is discarded even when the announcement carries no addresses (an old-version peer).
      service.handleAnnouncePacket(_announce(addresses: null), macBridge);
      expect(service.discoveredPeers, isEmpty);
    });

    test('伪装副本不会覆盖真实地址', () async {
      service.handleAnnouncePacket(
        _announce(addresses: [vmAddress]),
        vmAddress,
      );
      service.handleAnnouncePacket(_announce(addresses: [vmAddress]), macLan);
      service.handleAnnouncePacket(_announce(), macLan);
      await Future<void>.delayed(Duration.zero);

      expect(service.discoveredPeers.single.host, vmAddress);
      expect(
        events.where((e) => e.device.host == macLan),
        isEmpty,
        reason: '来源为本机地址的副本不应产生任何事件',
      );
    });

    test('通告列出对端地址时，来源不在其中则判定为被改写并丢弃', () {
      // A third LAN device sees a copy that was NAT-masqueraded as the Mac's LAN address.
      service.handleAnnouncePacket(
        _announce(addresses: [vmAddress, '172.17.0.1']),
        '192.168.201.196',
      );
      expect(service.discoveredPeers, isEmpty);
    });

    test('来源在通告地址列表中时接受', () {
      service.handleAnnouncePacket(
        _announce(addresses: [vmAddress, '172.17.0.1']),
        vmAddress,
      );
      expect(service.discoveredPeers.single.host, vmAddress);
    });

    test('兼容不带 addresses 字段的旧版本通告', () {
      service.handleAnnouncePacket(_announce(), '192.168.201.196');
      expect(service.discoveredPeers.single.host, '192.168.201.196');

      // An empty list likewise imposes no restriction.
      service.handleAnnouncePacket(
        _announce(fingerprint: 'other', addresses: const []),
        '192.168.201.200',
      );
      expect(service.discoveredPeers, hasLength(2));
    });

    test('重复通告产生 updated 事件而不是重复加入', () async {
      service.handleAnnouncePacket(_announce(), vmAddress);
      service.handleAnnouncePacket(_announce(), vmAddress);
      await Future<void>.delayed(Duration.zero);

      expect(service.discoveredPeers, hasLength(1));
      expect(events.map((e) => e.type), [
        PeerDeviceEventType.joined,
        PeerDeviceEventType.updated,
      ]);
    });

    test('非通告报文与非法数据被忽略且不抛出', () {
      service.handleAnnouncePacket(_announce(type: 'probe'), vmAddress);
      service.handleAnnouncePacket(utf8.encode('not json'), vmAddress);
      service.handleAnnouncePacket(utf8.encode('[1,2,3]'), vmAddress);
      service.handleAnnouncePacket(
        utf8.encode('{"type":"announce"}'),
        vmAddress,
      );
      expect(service.discoveredPeers, isEmpty);
    });
  });

  group('通告载荷', () {
    test('携带本机可达的 IPv4 地址（不含回环与链路本地），并按字典序排序', () {
      final payload = service.buildAnnouncePayload();

      expect(payload['type'], 'announce');
      expect(payload['fingerprint'], 'self-fingerprint');
      expect(payload['addresses'], [macBridge, macLan]);
    });

    test('announce payload is device-level only and carries no app list', () {
      final payload = service.buildAnnouncePayload();

      expect(payload.containsKey('apps'), isFalse);
      expect(payload['fingerprint'], 'self-fingerprint');
    });

    test('没有可用地址时省略 addresses，保持与旧版本一致', () {
      final bare = PeerDiscoveryService(
        deviceFingerprint: 'self-fingerprint',
        deviceDisplayName: 'zm.local',
        initialLocalAddresses: {'127.0.0.1', '::1', '169.254.9.9'},
      );
      addTearDown(bare.dispose);

      expect(bare.buildAnnouncePayload().containsKey('addresses'), isFalse);
    });

    test('通告载荷能被对端按相同规则解析', () {
      final vm = PeerDiscoveryService(
        deviceFingerprint: 'vm-fingerprint',
        deviceDisplayName: 'ubuntu-linux-2404',
        initialLocalAddresses: {vmAddress, '172.17.0.1'},
      );
      addTearDown(vm.dispose);

      final data = utf8.encode(jsonEncode(vm.buildAnnouncePayload()));
      service.handleAnnouncePacket(data, vmAddress);
      expect(service.discoveredPeers.single.host, vmAddress);

      // When the same announcement is NAT-masqueraded as the Mac's address, no new peer should appear.
      final other = PeerDiscoveryService(
        deviceFingerprint: 'self-2',
        deviceDisplayName: 'third',
        initialLocalAddresses: {'192.168.201.196'},
      );
      addTearDown(other.dispose);
      other.handleAnnouncePacket(data, macLan);
      expect(other.discoveredPeers, isEmpty);
    });
  });

  group('参与发现的网卡', () {
    test('虚拟机宿主侧网络需要参与发现', () {
      for (final name in [
        'bridge100', // Parallels / UTM shared network (macOS)
        'bridge101',
        'vmnet8', // VMware
        'vmnet1',
        'vboxnet0', // VirtualBox host-only network
        'virbr0', // libvirt
      ]) {
        expect(
          PeerDiscoveryService.isExcludedInterfaceName(name),
          isFalse,
          reason: name,
        );
      }
    });

    test('物理网卡参与发现', () {
      for (final name in ['en0', 'enp0s5', 'eth0', 'wlan0', 'wlp3s0', 'br0']) {
        expect(
          PeerDiscoveryService.isExcludedInterfaceName(name),
          isFalse,
          reason: name,
        );
      }
    });

    test('容器与隧道网卡不参与发现', () {
      for (final name in [
        'docker0',
        'br-1a2b3c4d5e6f',
        'veth1234',
        'utun3',
        'tun0',
        'tap0',
        'awdl0',
        'llw0',
        'podman0',
        'cni0',
        'flannel.1',
        'calico123',
        'weave',
      ]) {
        expect(
          PeerDiscoveryService.isExcludedInterfaceName(name),
          isTrue,
          reason: name,
        );
      }
    });

    test('网卡名大小写不敏感', () {
      expect(PeerDiscoveryService.isExcludedInterfaceName('Docker0'), isTrue);
      expect(
        PeerDiscoveryService.isExcludedInterfaceName('Bridge100'),
        isFalse,
      );
    });
  });
}
