/// AgentOS Runtime event definitions
library;

/// Notification level
enum RuntimeNotificationLevel { info, success, warning, error }

/// Host notification
///
/// The runtime never pops up UI itself; everything is passed up to the host through this structure.
/// [titleKey] / [messageKey] are i18n keys (desktop translates them with GetX,
/// embedding records the raw key or an English fallback directly).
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

/// Runtime event types
enum RuntimeEventType {
  /// Startup progress
  bootProgress,

  /// Port conflict (desktop shows a dialog, embedding logs/exits)
  portConflict,

  /// Notification pass-through
  notification,

  /// Fatal error
  fatalError,
}

/// Runtime event
class RuntimeEvent {
  final RuntimeEventType type;
  final String message;

  /// A portConflict event carries the port
  final int? port;

  /// A notification event carries the notification body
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
