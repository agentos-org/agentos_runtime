import 'package:agentos_api/agentos_api.dart';

/// Owns the AppKit subscriptions belonging to one Gateway generation.
class GatewayAppKitLifecycle {
  AppKitService? _service;
  Future<void> _retired = Future<void>.value();

  AppKitService? get service => _service;

  void replace(AppKitService service) {
    if (identical(_service, service)) return;
    final previous = _service;
    previous?.closeSubscriptions();
    if (previous != null) {
      _retired = Future.wait<void>([_retired, previous.subscriptionCleanup])
          .then((_) {});
    }
    _service = service;
  }

  Future<void> close() async {
    final previous = _service;
    _service = null;
    previous?.closeSubscriptions();
    await _retired;
    await previous?.subscriptionCleanup;
    _retired = Future<void>.value();
  }
}
