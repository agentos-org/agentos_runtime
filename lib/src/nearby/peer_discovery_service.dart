import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
///   1. Periodic multicast group re-join (every 5 min)
///   2. Network interface change detection (every 2 min)
///   3. Self-packet loopback watchdog (60 s timeout)
class PeerDiscoveryService {
  static final Logger _logger = Logger('PeerDiscoveryService');

  static const int multicastPort = 53417;
  static const String _multicastAddress = '224.0.0.167';
  static const Duration _announceInterval = Duration(seconds: 5);
  static const Duration _peerTimeout = Duration(seconds: 15);
  static const Duration _multicastRefreshInterval = Duration(minutes: 5);
  static const Duration _interfaceCheckInterval = Duration(minutes: 2);
  static const Duration _watchdogTimeout = Duration(seconds: 60);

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
  List<String> _knownInterfaceAddresses = [];

  PeerDiscoveryService({
    required this.deviceFingerprint,
    required String deviceDisplayName,
    UserProfile? userProfile,
  }) : _deviceDisplayName = deviceDisplayName,
       _userProfile = userProfile;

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

  Future<void> _bindSocket() async {
    _socket?.close();
    _socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      multicastPort,
      reuseAddress: true,
      reusePort: !Platform.isWindows,
    );

    _socket!.joinMulticast(InternetAddress(_multicastAddress));
    _socket!.broadcastEnabled = true;
    _lastReceivedAt = DateTime.now();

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

  /// Leave and rejoin the multicast group to refresh OS-level IGMP state.
  void _refreshMulticastMembership() {
    if (!_running || _refreshing || _socket == null) return;
    try {
      final group = InternetAddress(_multicastAddress);
      _socket!.leaveMulticast(group);
      _socket!.joinMulticast(group);
      _logger.fine('Multicast group membership refreshed');
    } catch (e) {
      _logger.warning(
        'Failed to refresh multicast membership: $e, triggering full rebind',
      );
      _refreshSocket();
    }
  }

  /// Detect network interface changes (IP address changes from sleep/wake,
  /// DHCP renewal, WiFi reconnect) and trigger a full socket recreation.
  Future<void> _checkInterfaceChanges() async {
    if (!_running || _refreshing) return;
    try {
      final interfaces = await NetworkInterface.list();
      final current = interfaces
          .expand((i) => i.addresses)
          .map((a) => a.address)
          .toList()
        ..sort();

      if (!_listEquals(current, _knownInterfaceAddresses)) {
        _logger.info('Network interface change detected, refreshing socket');
        _knownInterfaceAddresses = current;
        await _refreshSocket();
      }
    } catch (e) {
      _logger.fine('Interface check failed: $e');
    }
  }

  Future<void> _snapshotInterfaces() async {
    try {
      final interfaces = await NetworkInterface.list();
      _knownInterfaceAddresses = interfaces
          .expand((i) => i.addresses)
          .map((a) => a.address)
          .toList()
        ..sort();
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
      try {
        _socket?.leaveMulticast(InternetAddress(_multicastAddress));
      } catch (_) {}
      _socket?.close();
      _socket = null;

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

    try {
      _socket?.leaveMulticast(InternetAddress(_multicastAddress));
    } catch (_) {}
    _socket?.close();
    _socket = null;

    for (final peer in _peers.values.toList()) {
      _peerEventController.add(PeerDeviceEvent(
        type: PeerDeviceEventType.left,
        device: peer.device,
      ));
    }
    _peers.clear();
    _knownInterfaceAddresses = [];
    _logger.info('PeerDiscoveryService stopped');
  }

  void _announce() {
    if (_socket == null) return;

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

    final message = jsonEncode({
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
      'apps': appsPayload,
    });

    final data = utf8.encode(message);
    try {
      _socket!.send(
        data,
        InternetAddress(_multicastAddress),
        multicastPort,
      );
    } catch (e) {
      _logger.warning('Failed to send announce packet: $e');
      _refreshSocket();
    }
  }

  void _handleDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    if (datagram == null) return;
    _lastReceivedAt = DateTime.now();

    try {
      final raw = utf8.decode(datagram.data);
      final message = jsonDecode(raw) as Map<String, dynamic>;
      final type = message['type'] as String?;
      if (type != 'announce') {
        _logger.fine('Ignored non-announce packet from ${datagram.address.address}: type=$type');
        return;
      }

      final fingerprint = message['fingerprint'] as String?;
      if (fingerprint == null || fingerprint == deviceFingerprint) return;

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

      // _logger.info(
      //   'Received announce from ${datagram.address.address}:$port '
      //   '| fingerprint=$fingerprint '
      //   '| alias="$alias" '
      //   '| deviceModel="$deviceModel" '
      //   '| deviceType=$deviceType '
      //   '| avatarUrl=${avatarUrl ?? "null"} '
      //   '| apps=${apps.map((a) => a.bundleId).join(",")}',
      // );

      final device = PeerDevice(
        deviceId: fingerprint,
        name: alias.isNotEmpty ? alias : 'Unknown',
        avatarUrl: avatarUrl,
        deviceName: deviceModel.isNotEmpty ? deviceModel : 'Unknown Device',
        deviceType: deviceType,
        host: datagram.address.address,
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
      _logger.warning('Failed to parse discovery packet from ${datagram.address.address}: $e');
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
