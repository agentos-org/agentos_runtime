/// Third-party app catalog abstraction
///
/// The runtime only knows this interface:
/// - desktop injects an implementation that aggregates BundledAppService + InstalledAppService;
/// - embedding uses [EmptyAppCatalog], which naturally excludes built-in/external third-party apps.
library;

import 'dart:async';

import 'package:agentos_api/agentos_api.dart' show AppInfo;

/// App catalog provider
abstract class AppCatalogProvider {
  const AppCatalogProvider();

  /// Get the list of app information (for ServiceLocator / the kernel app preset)
  Future<List<AppInfo>> getAppInfoList();

  /// App list change notification (GatewayHost subscribes to sync the preset to the kernel)
  Stream<void> get changes;
}

/// Empty implementation: no third-party apps at all (embedded default)
class EmptyAppCatalog extends AppCatalogProvider {
  const EmptyAppCatalog();

  @override
  Future<List<AppInfo>> getAppInfoList() async => const [];

  @override
  Stream<void> get changes => const Stream.empty();
}
