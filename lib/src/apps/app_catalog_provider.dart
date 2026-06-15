/// 第三方应用目录抽象
///
/// runtime 只认本接口：
/// - desktop 注入聚合 BundledAppService + InstalledAppService 的实现；
/// - embedding 使用 [EmptyAppCatalog]，天然排除内置/外置第三方应用。
library;

import 'dart:async';

import 'package:agentos_api/agentos_api.dart' show AppInfo;

/// 应用目录提供方
abstract class AppCatalogProvider {
  const AppCatalogProvider();

  /// 获取应用信息列表（供 ServiceLocator / kernel app preset 使用）
  Future<List<AppInfo>> getAppInfoList();

  /// 应用列表变更通知（GatewayHost 订阅以同步 preset 到 kernel）
  Stream<void> get changes;
}

/// 空实现：无任何第三方应用（嵌入式默认）
class EmptyAppCatalog extends AppCatalogProvider {
  const EmptyAppCatalog();

  @override
  Future<List<AppInfo>> getAppInfoList() async => const [];

  @override
  Stream<void> get changes => const Stream.empty();
}
