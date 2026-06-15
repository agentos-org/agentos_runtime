/// AgentOS Runtime 事件定义
library;

/// 通知级别
enum RuntimeNotificationLevel { info, success, warning, error }

/// 宿主通知
///
/// runtime 内部不直接弹 UI，统一通过该结构上抛给宿主。
/// [titleKey] / [messageKey] 为 i18n key（desktop 用 GetX 翻译，
/// embedding 直接记录原始 key 或英文回退）。
class RuntimeNotification {
  final RuntimeNotificationLevel level;
  final String titleKey;
  final String messageKey;
  final Map<String, String>? params;

  const RuntimeNotification({
    required this.level,
    required this.titleKey,
    required this.messageKey,
    this.params,
  });

  @override
  String toString() =>
      'RuntimeNotification(${level.name}, $titleKey, $messageKey'
      '${params != null ? ", $params" : ""})';
}

/// runtime 事件类型
enum RuntimeEventType {
  /// 启动进度
  bootProgress,

  /// 端口冲突（desktop 弹窗处理，embedding 记录日志/退出）
  portConflict,

  /// 通知透传
  notification,

  /// 致命错误
  fatalError,
}

/// runtime 事件
class RuntimeEvent {
  final RuntimeEventType type;
  final String message;

  /// portConflict 事件携带端口
  final int? port;

  /// notification 事件携带通知体
  final RuntimeNotification? notification;

  const RuntimeEvent({
    required this.type,
    required this.message,
    this.port,
    this.notification,
  });

  @override
  String toString() => 'RuntimeEvent(${type.name}, $message'
      '${port != null ? ", port=$port" : ""})';
}
