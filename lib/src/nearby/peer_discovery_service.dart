import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agentos_api/agentos_api.dart';
import 'package:logging/logging.dart';

/// LocalSend-compatible peer discovery using UDP multicast.
///
/// Uses a custom port (53417) to avoid conflicts with standard LocalSend
/// installations. Only discovers other AgentOS instances.
///
/// Supports per-app registration: registered apps are included in the
/// multicast announcement so that peers can display each app on each device.
///
/// Employs a multi-layered health mechanism to survive OS-level multicast
/// state corruption caused by sleep/wake, DHCP renewal, or interface changes:
///   1. Periodic multicast group re-join on ALL valid interfaces (every 5 min)
///   2. Network interface change detection (every 2 min)
///   3. Self-packet loopback watchdog (60 s timeout)
///   4. Per-interface multicast join for multi-NIC environments
///   5. Per-interface announce sending to reach all subnets
///
/// Virtual-machine networks (Parallels / VMware / VirtualBox / libvirt) are
/// supported in both directions:
///   * the host joins and announces on the host-side VM network interfaces
///     (`bridge100`, `vmnet8`, `virbr0`, ...), and every announce socket pins
///     its egress interface with `IP_MULTICAST_IF` (macOS otherwise sends all
///     multicast through the default route and ignores the bound address);
///   * a VM's announce is often NAT-forwarded onto the physical LAN with the
///     host's address as source. Such copies are dropped, so a peer is never
///     resolved to an address that only leads back to the receiving host.
///     Announces carry the sender's own addresses (`addresses`) so receivers
///     can recognise a rewritten source even when it is not their own.
class PeerDiscoveryService {
  static final Logger _logger = Logger('PeerDiscoveryService');

  static const int multicastPort = 53417;
  static const String _multicastAddress = '224.0.0.167';
  static const Duration _announceInterval = Duration(seconds: 5);
  static const Duration _peerTimeout = Duration(seconds: 15);
  static const Duration _multicastRefreshInterval = Duration(minutes: 5);
  static const Duration _interfaceCheckInterval = Duration(minutes: 2);
  static const Duration _watchdogTimeout = Duration(seconds: 60);

  /// Interface name prefixes that are known container/tunnel adapters.
  /// Multicast on these typically fails or causes routing confusion.
  ///
  /// Host-side virtual-machine networks (`bridge100` from Parallels/UTM,
  /// `vmnet8`, `vboxnet0`, `virbr0`) are intentionally NOT listed: peers in
  /// the VMs are only reachable through them.
  static const _excludedInterfacePrefixes = [
    'docker',
    'br-',
    'veth',
    'tun',
    'tap',
    'utun',
    'awdl',
    'llw',
    'podman',
    'cni',
    'flannel',
    'calico',
    'weave',
  ];

  /// Whether an interface with this name must not take part in discovery.
  static bool isExcludedInterfaceName(String name) {
    final lower = name.toLowerCase();
    return _excludedInterfacePrefixes.any(lower.startsWith);
  }

  final String deviceFingerprint;
  String _deviceDisplayName;
  UserProfile? _userProfile;

  final Map<String, DiscoveryRegistration> _registeredApps = {};
  final Map<String, _DiscoveredPeer> _peers = {};
  final _peerEventController = StreamController<PeerDeviceEvent>.broadcast();

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  Timer? _multicastRefreshTimer;
  Timer? _interfaceCheckTimer;
  Timer? _watchdogTimer;
  bool _running = false;
  bool _refreshing = false;
  DateTime _lastReceivedAt = DateTime.now();

  /// Tracked as "interfaceName:ip" pairs for accurate change detection.
  List<String> _knownInterfaceSignatures = [];

  /// Network interfaces currently joined to the multicast group.
  final List<NetworkInterface> _joinedInterfaces = [];

  /// Per-interface sockets used to send announce packets on each subnet.
  /// Key: interface address string. Value: bound socket.
  final Map<String, RawDatagramSocket> _announceSockets = {};

  /// Every address currently assigned to a local interface (as text).
  ///
  /// A datagram whose source is one of these did not come from another host:
  /// it is either this host's own traffic or a copy that a virtual network's
  /// NAT rewrote to this host's address.
  Set<String> _localAddresses;

  PeerDiscoveryService({
    required this.deviceFingerprint,
    required String deviceDisplayName,
    UserProfile? userProfile,
    Set<String> initialLocalAddresses = const {},
  }) : _deviceDisplayName = deviceDisplayName,
       _userProfile = userProfile,
       _localAddresses = Set<String>.of(initialLocalAddresses);

  List<PeerDevice> get discoveredPeers =>
      _peers.values.map((p) => p.device).toList();

  Stream<PeerDeviceEvent> get peerEventStream => _peerEventController.stream;

  List<DiscoveryRegistration> get registeredApps =>
      _registeredApps.values.toList();

  void registerApp(DiscoveryRegistration registration) {
    _registeredApps[registration.bundleId] = registration;
    _logger.info('App registered for discovery: ${registration.bundleId}');
    if (_running) _announce();
  }

  void unregisterApp(String bundleId) {
    _registeredApps.remove(bundleId);
    _logger.info('App unregistered from discovery: $bundleId');
    if (_running) _announce();
  }

  void updateLocalProfile(UserProfile? profile) {
    _userProfile = profile;
    _refreshRegisteredAppsProfile(profile);
    if (_running) _announce();
  }

  void _refreshRegisteredAppsProfile(UserProfile? profile) {
    final updatedEntries = <String, DiscoveryRegistration>{};
    for (final entry in _registeredApps.entries) {
      final reg = entry.value;
      updatedEntries[entry.key] = DiscoveryRegistration(
        bundleId: reg.bundleId,
        userId: reg.userId,
        username: profile?.name ?? reg.username,
        appName: reg.appName,
        avatarUrl: profile?.avatarUrl ?? reg.avatarUrl,
        receivePolicy: reg.receivePolicy,
      );
    }
    _registeredApps.addAll(updatedEntries);
  }

  void updateDeviceName(String name) {
    _deviceDisplayName = name;
  }

  Future<void> start() async {
    if (_running) return;
    _running = true;

    try {
      await _bindSocket();
    } catch (e) {
      _logger.severe('PeerDiscoveryService failed to start: $e');
      _running = false;
      rethrow;
    }

    _announceTimer = Timer.periodic(_announceInterval, (_) => _announce());
    _cleanupTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _cleanupStalePeers(),
    );
    _multicastRefreshTimer = Timer.periodic(
      _multicastRefreshInterval,
      (_) => _refreshMulticastMembership(),
    );
    _interfaceCheckTimer = Timer.periodic(
      _interfaceCheckInterval,
      (_) => _checkInterfaceChanges(),
    );
    _watchdogTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _checkWatchdog(),
    );

    await _snapshotInterfaces();
    _announce();
    _logger.info('PeerDiscoveryService started on port $multicastPort');
  }

  /// Returns valid network interfaces, filtering out loopback, link-local,
  /// IPv6, and known container/tunnel adapters.
  ///
  /// Also refreshes [_localAddresses] from the full interface list.
  Future<List<NetworkInterface>> _getValidInterfaces() async {
    final allInterfaces = await NetworkInterface.list();
    final result = <NetworkInterface>[];

    _localAddresses = {
      for (final iface in allInterfaces)
        for (final addr in iface.addresses) addr.address,
    };

    for (final iface in allInterfaces) {
      // Skip known container/tunnel interface name prefixes
      if (isExcludedInterfaceName(iface.name)) {
        continue;
      }

      // Only keep interfaces with at least one valid IPv4 address
      final hasValidIpv4 = iface.addresses.any((addr) =>
          addr.type == InternetAddressType.IPv4 &&
          !addr.isLoopback &&
          !addr.isLinkLocal &&
          !addr.address.startsWith('169.254.'));

      if (hasValidIpv4) {
        result.add(iface);
      }
    }

    return result;
  }

  Future<void> _bindSocket() async {
    _socket?.close();
    _closeAnnounceSockets();
    _joinedInterfaces.clear();

    _socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      multicastPort,
      reuseAddress: true,
      reusePort: !Platform.isWindows,
    );
    _socket!.broadcastEnabled = true;
    _lastReceivedAt = DateTime.now();

    // Join multicast group on ALL valid network interfaces
    final group = InternetAddress(_multicastAddress);
    final validInterfaces = await _getValidInterfaces();

    if (validInterfaces.isEmpty) {
      // Fallback: join on default interface (OS-chosen)
      try {
        _socket!.joinMulticast(group);
        _logger.info('No valid interfaces found, joined multicast on default');
      } catch (e) {
        _logger.warning('Failed to join multicast on default interface: $e');
      }
    } else {
      for (final iface in validInterfaces) {
        try {
          _socket!.joinMulticast(group, iface);
          _joinedInterfaces.add(iface);
          _logger.info(
            'Joined multicast on ${iface.name} '
            '(${iface.addresses.map((a) => a.address).join(", ")})',
          );
        } catch (e) {
          _logger.fine(
            'Could not join multicast on ${iface.name}: $e',
          );
        }
      }
      if (_joinedInterfaces.isEmpty) {
        // All per-interface joins failed; try default as last resort
        try {
          _socket!.joinMulticast(group);
          _logger.warning('All per-interface joins failed, fell back to default');
        } catch (e) {
          _logger.warning('Default multicast join also failed: $e');
        }
      }
    }

    // Create per-interface announce sockets for outbound multicast
    await _createAnnounceSockets(validInterfaces);

    _socket!.listen(
      _handleDatagram,
      onError: (e) {
        _logger.warning('Socket stream error: $e');
        _refreshSocket();
      },
      onDone: () {
        _logger.warning('Socket stream closed unexpectedly');
        _refreshSocket();
      },
    );
  }

  /// Creates per-interface UDP sockets for sending announce packets.
  /// Each socket is bound to a specific interface IP so multicast
  /// packets go out on that interface.
  Future<void> _createAnnounceSockets(
      List<NetworkInterface> interfaces) async {
    _closeAnnounceSockets();

    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        if (addr.type != InternetAddressType.IPv4 ||
            addr.isLoopback ||
            addr.isLinkLocal) {
          continue;
        }
        try {
          final sock = await RawDatagramSocket.bind(
            addr,
            0, // ephemeral port for sending
            reuseAddress: true,
          );
          sock.broadcastEnabled = true;
          sock.multicastLoopback = false;
          _selectMulticastInterface(sock, addr);
          _announceSockets[addr.address] = sock;
        } catch (e) {
          _logger.fine(
            'Could not create announce socket on ${iface.name}/${addr.address}: $e',
          );
        }
      }
    }

    if (_announceSockets.isNotEmpty) {
      _logger.info(
        'Created ${_announceSockets.length} announce socket(s): '
        '${_announceSockets.keys.join(", ")}',
      );
    }
  }

  /// `IP_MULTICAST_IF` option number: 32 on Linux/Android, 9 on macOS/iOS and
  /// Windows (BSD and Winsock values).
  static int get _ipMulticastIfOption =>
      (Platform.isLinux || Platform.isAndroid) ? 32 : 9;

  /// Forces multicast sent from [socket] out of the interface that owns
  /// [address].
  ///
  /// Linux already honours the bound source address, but macOS sends all
  /// multicast through the default-route interface regardless of it, so the
  /// announce never reached VM networks such as Parallels' `bridge100`.
  void _selectMulticastInterface(
    RawDatagramSocket socket,
    InternetAddress address,
  ) {
    try {
      socket.setRawOption(
        RawSocketOption(
          RawSocketOption.levelIPv4,
          _ipMulticastIfOption,
          Uint8List.fromList(address.rawAddress),
        ),
      );
    } catch (e) {
      _logger.fine(
        'Could not pin multicast interface to ${address.address}: $e',
      );
    }
  }

  void _closeAnnounceSockets() {
    for (final sock in _announceSockets.values) {
      try {
        sock.close();
      } catch (_) {}
    }
    _announceSockets.clear();
  }

  /// Leave and rejoin the multicast group on ALL valid interfaces to refresh
  /// OS-level IGMP state.
  Future<void> _refreshMulticastMembership() async {
    if (!_running || _refreshing || _socket == null) return;

    final group = InternetAddress(_multicastAddress);
    final validInterfaces = await _getValidInterfaces();

    // Leave on previously joined interfaces
    for (final iface in _joinedInterfaces) {
      try {
        _socket!.leaveMulticast(group, iface);
      } catch (_) {}
    }
    _joinedInterfaces.clear();

    // Rejoin on current valid interfaces
    if (validInterfaces.isEmpty) {
      try {
        _socket!.leaveMulticast(group);
      } catch (_) {}
      try {
        _socket!.joinMulticast(group);
        _logger.fine('Multicast membership refreshed on default interface');
      } catch (e) {
        _logger.warning(
          'Failed to refresh multicast membership: $e, triggering full rebind',
        );
        _refreshSocket();
        return;
      }
    } else {
      for (final iface in validInterfaces) {
        try {
          _socket!.joinMulticast(group, iface);
          _joinedInterfaces.add(iface);
        } catch (e) {
          _logger.fine(
            'Could not rejoin multicast on ${iface.name}: $e',
          );
        }
      }
      if (_joinedInterfaces.isEmpty) {
        _logger.warning(
          'All per-interface rejoins failed, triggering full rebind',
        );
        _refreshSocket();
        return;
      }
    }

    // Recreate announce sockets for current interfaces
    await _createAnnounceSockets(validInterfaces);
    _logger.fine(
      'Multicast membership refreshed on ${_joinedInterfaces.length} interface(s)',
    );
  }

  /// Detect network interface changes (IP address changes from sleep/wake,
  /// DHCP renewal, WiFi reconnect, adapter plug/unplug) and trigger a full
  /// socket recreation.
  Future<void> _checkInterfaceChanges() async {
    if (!_running || _refreshing) return;
    try {
      final current = await _buildInterfaceSignatures();

      if (!_listEquals(current, _knownInterfaceSignatures)) {
        _logger.info(
          'Network interface change detected '
          '(was ${_knownInterfaceSignatures.length} sig(s), '
          'now ${current.length} sig(s)), refreshing socket',
        );
        _knownInterfaceSignatures = current;
        await _refreshSocket();
      }
    } catch (e) {
      _logger.fine('Interface check failed: $e');
    }
  }

  /// Build a sorted list of "interfaceName:ip" signatures for all interfaces,
  /// used for accurate change detection that considers both adapter identity
  /// and assigned addresses.
  Future<List<String>> _buildInterfaceSignatures() async {
    final interfaces = await NetworkInterface.list();
    final sigs = <String>[];
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        sigs.add('${iface.name}:${addr.address}');
      }
    }
    sigs.sort();
    return sigs;
  }

  Future<void> _snapshotInterfaces() async {
    try {
      _knownInterfaceSignatures = await _buildInterfaceSignatures();
    } catch (_) {}
  }

  /// Self-packet loopback watchdog: if no UDP datagram (including our own
  /// multicast-loopback packets) is received for [_watchdogTimeout],
  /// the socket is presumed dead and is fully recreated.
  void _checkWatchdog() {
    if (!_running || _refreshing) return;
    final elapsed = DateTime.now().difference(_lastReceivedAt);
    if (elapsed > _watchdogTimeout) {
      _logger.warning(
        'Watchdog: no packets received for ${elapsed.inSeconds}s, '
        'refreshing socket',
      );
      _refreshSocket();
    }
  }

  /// Fully recreate the multicast socket. Called when health checks detect
  /// that the socket is no longer functional.
  Future<void> _refreshSocket() async {
    if (!_running || _refreshing) return;
    _refreshing = true;
    try {
      final group = InternetAddress(_multicastAddress);
      for (final iface in _joinedInterfaces) {
        try {
          _socket?.leaveMulticast(group, iface);
        } catch (_) {}
      }
      _joinedInterfaces.clear();
      // Also try leaving the default (in case we joined without interface)
      try {
        _socket?.leaveMulticast(group);
      } catch (_) {}
      _socket?.close();
      _socket = null;
      _closeAnnounceSockets();

      await Future.delayed(const Duration(milliseconds: 500));
      if (!_running) return;

      await _bindSocket();
      _announce();
      _logger.info('Socket refreshed successfully');
    } catch (e) {
      _logger.warning('Socket refresh failed: $e');
    } finally {
      _refreshing = false;
    }
  }

  void stop() {
    _running = false;
    _announceTimer?.cancel();
    _cleanupTimer?.cancel();
    _multicastRefreshTimer?.cancel();
    _interfaceCheckTimer?.cancel();
    _watchdogTimer?.cancel();
    _announceTimer = null;
    _cleanupTimer = null;
    _multicastRefreshTimer = null;
    _interfaceCheckTimer = null;
    _watchdogTimer = null;
    _refreshing = false;

    final group = InternetAddress(_multicastAddress);
    for (final iface in _joinedInterfaces) {
      try {
        _socket?.leaveMulticast(group, iface);
      } catch (_) {}
    }
    _joinedInterfaces.clear();
    try {
      _socket?.leaveMulticast(group);
    } catch (_) {}
    _socket?.close();
    _socket = null;
    _closeAnnounceSockets();

    for (final peer in _peers.values.toList()) {
      _peerEventController.add(PeerDeviceEvent(
        type: PeerDeviceEventType.left,
        device: peer.device,
      ));
    }
    _peers.clear();
    _knownInterfaceSignatures = [];
    _logger.info('PeerDiscoveryService stopped');
  }

  /// This host's own IPv4 addresses (no loopback / link-local), sorted.
  ///
  /// Sent with every announce so receivers can tell when the datagram's source
  /// address was rewritten on the way (e.g. by a hypervisor's NAT).
  List<String> get advertisedAddresses {
    final result = <String>[];
    for (final text in _localAddresses) {
      final addr = InternetAddress.tryParse(text);
      if (addr == null ||
          addr.type != InternetAddressType.IPv4 ||
          addr.isLoopback ||
          addr.isLinkLocal) {
        continue;
      }
      result.add(text);
    }
    result.sort();
    return result;
  }

  /// The JSON body of this device's multicast announcement.
  Map<String, dynamic> buildAnnouncePayload() {
    final appsPayload = _registeredApps.values.map((r) => {
      'bundleId': r.bundleId,
      if (r.userId != null) 'userId': r.userId,
      if (r.username != null) 'username': r.username,
      if (r.appName != null) 'appName': r.appName,
      if (r.avatarUrl != null) 'avatarUrl': r.avatarUrl,
    }).toList();

    final effectiveDisplayName = _deviceDisplayName.isNotEmpty
        ? _deviceDisplayName
        : Platform.localHostname;
    final addresses = advertisedAddresses;

    return {
      'type': 'announce',
      'fingerprint': deviceFingerprint,
      'alias': _userProfile?.name ?? effectiveDisplayName,
      'deviceModel': effectiveDisplayName,
      'deviceType': _getDeviceType(),
      'port': multicastPort,
      'protocol': 'https',
      'version': '2.1',
      if (_userProfile?.avatarUrl != null)
        'avatarUrl': _userProfile!.avatarUrl,
      if (addresses.isNotEmpty) 'addresses': addresses,
      'apps': appsPayload,
    };
  }

  void _announce() {
    if (_socket == null) return;

    final data = utf8.encode(jsonEncode(buildAnnouncePayload()));
    final dest = InternetAddress(_multicastAddress);

    if (_announceSockets.isEmpty) {
      // No per-interface sockets; send via the main socket (default route)
      try {
        _socket!.send(data, dest, multicastPort);
      } catch (e) {
        _logger.warning('Failed to send announce packet: $e');
        _refreshSocket();
      }
    } else {
      // Send on each per-interface socket to cover all subnets
      bool anySent = false;
      for (final entry in _announceSockets.entries) {
        try {
          entry.value.send(data, dest, multicastPort);
          anySent = true;
        } catch (e) {
          _logger.fine(
            'Failed to send announce on ${entry.key}: $e',
          );
        }
      }
      // Also send on main socket as fallback
      try {
        _socket!.send(data, dest, multicastPort);
        anySent = true;
      } catch (_) {}

      if (!anySent) {
        _logger.warning('Failed to send announce on any interface');
        _refreshSocket();
      }
    }
  }

  void _handleDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    if (datagram == null) return;
    _lastReceivedAt = DateTime.now();
    handleAnnouncePacket(datagram.data, datagram.address.address);
  }

  /// Processes one received discovery datagram.
  ///
  /// [sourceAddress] is the datagram's source IP. It becomes the peer's host,
  /// so packets whose source cannot lead to the sender are dropped:
  ///   * the source is one of this host's own addresses: a hypervisor NAT
  ///     (Parallels / VMware / ...) forwarded a VM's multicast onto the LAN
  ///     with the host's address, and connecting there would reach ourselves;
  ///   * the announce lists the sender's addresses and the source is not one
  ///     of them: the source was rewritten on the way (seen from a third host).
  /// The same VM's announce still arrives with its real address on the host's
  /// VM-network interface, which is the copy that is kept.
  void handleAnnouncePacket(List<int> data, String sourceAddress) {
    try {
      final raw = utf8.decode(data);
      final message = jsonDecode(raw) as Map<String, dynamic>;
      final type = message['type'] as String?;
      if (type != 'announce') {
        _logger.fine('Ignored non-announce packet from $sourceAddress: type=$type');
        return;
      }

      final fingerprint = message['fingerprint'] as String?;
      if (fingerprint == null || fingerprint == deviceFingerprint) return;

      if (_localAddresses.contains(sourceAddress)) {
        _logger.fine(
          'Ignored announce from $fingerprint: source $sourceAddress is a '
          'local address (NAT-forwarded copy)',
        );
        return;
      }
      final advertised = (message['addresses'] as List?)
          ?.whereType<String>()
          .toSet();
      if (advertised != null &&
          advertised.isNotEmpty &&
          !advertised.contains(sourceAddress)) {
        _logger.fine(
          'Ignored announce from $fingerprint: source $sourceAddress is not '
          'among its addresses ${advertised.join(", ")} (rewritten source)',
        );
        return;
      }

      final alias = message['alias'] as String? ?? '';
      final deviceModel = message['deviceModel'] as String? ?? '';
      final avatarUrl = message['avatarUrl'] as String?;
      final deviceType = message['deviceType'] as String? ?? 'desktop';
      final port = message['port'] as int? ?? multicastPort;

      final rawApps = message['apps'] as List?;
      final apps = rawApps
          ?.map((a) {
            if (a is! Map<String, dynamic>) return null;
            return PeerApp.fromJson(a);
          })
          .whereType<PeerApp>()
          .toList() ?? const <PeerApp>[];

      final device = PeerDevice(
        deviceId: fingerprint,
        name: alias.isNotEmpty ? alias : 'Unknown',
        avatarUrl: avatarUrl,
        deviceName: deviceModel.isNotEmpty ? deviceModel : 'Unknown Device',
        deviceType: deviceType,
        host: sourceAddress,
        port: port,
        apps: apps,
      );

      final existing = _peers[fingerprint];
      if (existing == null) {
        _peers[fingerprint] = _DiscoveredPeer(device: device);
        _peerEventController.add(PeerDeviceEvent(
          type: PeerDeviceEventType.joined,
          device: device,
        ));
        _logger.info('Peer joined: ${device.name} (${device.host}) with ${apps.length} app(s)');
      } else {
        existing.device = device;
        existing.lastSeen = DateTime.now();
        _peerEventController.add(PeerDeviceEvent(
          type: PeerDeviceEventType.updated,
          device: device,
        ));
      }
    } catch (e) {
      _logger.warning('Failed to parse discovery packet from $sourceAddress: $e');
    }
  }

  void _cleanupStalePeers() {
    final now = DateTime.now();
    final stale = <String>[];

    for (final entry in _peers.entries) {
      if (now.difference(entry.value.lastSeen) > _peerTimeout) {
        stale.add(entry.key);
      }
    }

    for (final id in stale) {
      final peer = _peers.remove(id);
      if (peer != null) {
        _peerEventController.add(PeerDeviceEvent(
          type: PeerDeviceEventType.left,
          device: peer.device,
        ));
        _logger.info('Peer left: ${peer.device.name}');
      }
    }
  }

  String _getDeviceType() {
    if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
      return 'desktop';
    }
    if (Platform.isAndroid || Platform.isIOS) {
      return 'mobile';
    }
    return 'desktop';
  }

  void dispose() {
    stop();
    _peerEventController.close();
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _DiscoveredPeer {
  PeerDevice device;
  DateTime lastSeen;

  _DiscoveredPeer({required this.device}) : lastSeen = DateTime.now();
}
