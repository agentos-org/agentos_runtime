/// AgentOS Runtime 平台宿主抽象
///
/// runtime 唯一感知宿主差异的接口。desktop 实现 FlutterRuntimeHost，
/// embedding 实现 EmbeddedRuntimeHost。
library;

import 'runtime_events.dart';

/// 运行档位
enum RuntimeProfile {
  /// 桌面端：全量服务
  desktop,

  /// 嵌入式：资源受限，按需启动非核心服务
  embedded,
}

/// 平台宿主接口
abstract class RuntimeHost {
  /// 数据根目录（desktop: 精简后的 `com.litevar.agentos`；embedding: 配置项指定）
  String get dataDir;

  /// 外部服务二进制查找根目录列表（按优先级，可为空）
  ///
  /// 各受管服务在自身默认查找路径之前会优先检查这些目录。
  List<String> get binSearchPaths;

  /// 服务子进程日志目录（null 表示使用 dataDir/logs）
  String? serviceLogDir(String serviceName);

  /// 读取内置资产（如内置模型清单 JSON）
  ///
  /// [key] 为资产相对路径，如 `assets/data/models/builtin_models.json`。
  /// desktop 走 rootBundle，embedding 走可执行文件旁的资产目录。
  Future<String> loadAsset(String key);

  /// 宿主通知回调（desktop -> NotificationService；embedding -> 日志）
  void notify(RuntimeNotification notification);

  /// 运行档位
  RuntimeProfile get profile;
}

/// runtime 内部使用的全局环境访问点
///
/// 由 [AgentOSRuntime.create] / [RuntimeEnv.bind] 在启动早期绑定，
/// 使迁移自桌面端的服务代码可以在不依赖 Flutter 的情况下获取
/// 数据目录、资产与通知等宿主能力。
class RuntimeEnv {
  RuntimeEnv._();

  static RuntimeHost? _host;
  static List<String> _legacyDataDirs = const [];

  /// 绑定宿主（幂等：重复绑定以最后一次为准）
  ///
  /// [legacyDataDirs] 供 0.5.3 换根迁移使用；通常由 [AgentOSRuntime.create]
  /// 从 [RuntimeConfig] 注入，宿主实现无需感知。
  static void bind(
    RuntimeHost host, {
    List<String> legacyDataDirs = const [],
  }) {
    _host = host;
    _legacyDataDirs = List.of(legacyDataDirs);
  }

  static bool get isBound => _host != null;

  static RuntimeHost get host {
    final h = _host;
    if (h == null) {
      throw StateError(
        'RuntimeEnv 未绑定宿主，请先调用 AgentOSRuntime.create() 或 RuntimeEnv.bind()。',
      );
    }
    return h;
  }

  /// 旧版数据根候选（换根迁移用；未绑定时为空）
  static List<String> get legacyDataDirs => List.unmodifiable(_legacyDataDirs);

  /// 数据根目录
  static String get dataDir => host.dataDir;

  /// 二进制查找目录
  static List<String> get binSearchPaths => host.binSearchPaths;

  /// 服务日志目录
  static String? serviceLogDir(String serviceName) =>
      host.serviceLogDir(serviceName);

  /// 读取内置资产
  static Future<String> loadAsset(String key) => host.loadAsset(key);

  /// 发送宿主通知
  static void notify(RuntimeNotification notification) =>
      host.notify(notification);

  /// 运行档位（未绑定时按 desktop 处理）
  static RuntimeProfile get profile =>
      _host?.profile ?? RuntimeProfile.desktop;
}
