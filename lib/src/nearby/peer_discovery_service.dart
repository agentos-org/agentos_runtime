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
class PeerDiscoveryService {
  static final Logger _logger = Logger('PeerDiscoveryService');

  static const int multicastPort = 53417;
  static const String _multicastAddress = '224.0.0.167';
  static const Duration _announceInterval = Duration(seconds: 5);
  static const Duration _peerTimeout = Duration(seconds: 15);

  final String deviceFingerprint;
  String _deviceDisplayName;
  UserProfile? _userProfile;

  final Map<String, DiscoveryRegistration> _registeredApps = {};
  final Map<String, _DiscoveredPeer> _peers = {};
  final _peerEventController = StreamController<PeerDeviceEvent>.broadcast();

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  bool _running = false;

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
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        multicastPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );

      _socket!.joinMulticast(InternetAddress(_multicastAddress));
      _socket!.broadcastEnabled = true;

      _socket!.listen(_handleDatagram);

      _announceTimer = Timer.periodic(_announceInterval, (_) => _announce());
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _cleanupStalePeers(),
      );

      _announce();
      _logger.info('PeerDiscoveryService started on port $multicastPort');
    } catch (e) {
      _logger.severe('PeerDiscoveryService failed to start: $e');
      _running = false;
    }
  }

  void stop() {
    _running = false;
    _announceTimer?.cancel();
    _cleanupTimer?.cancel();
    _socket?.close();
    _socket = null;

    for (final peer in _peers.values.toList()) {
      _peerEventController.add(PeerDeviceEvent(
        type: PeerDeviceEventType.left,
        device: peer.device,
      ));
    }
    _peers.clear();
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
    _socket!.send(
      data,
      InternetAddress(_multicastAddress),
      multicastPort,
    );
  }

  void _handleDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    if (datagram == null) return;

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
}

class _DiscoveredPeer {
  PeerDevice device;
  DateTime lastSeen;

  _DiscoveredPeer({required this.device}) : lastSeen = DateTime.now();
}
