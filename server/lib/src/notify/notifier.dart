/// A push notification.
class AppNotification {
  final String title;
  final String message;

  /// 1 (min) … 5 (max); 3 = default, from 4 on it is delivered as urgent.
  final int priority;

  /// Path in the web UI to open on click, e.g. "/vertretungen".
  final String? clickPath;

  const AppNotification({
    required this.title,
    required this.message,
    this.priority = 3,
    this.clickPath,
  });

  @override
  String toString() => '$title: $message';
}

abstract interface class Notifier {
  /// Human-readable target, e.g. "2 Geräte" (no secrets).
  String get description;

  /// False while there is nobody to send to (no device registered).
  bool get delivers;

  /// Sends [notification]; throws [NotifyException] on failure.
  Future<void> send(AppNotification notification);
}

/// Tells which child a notification is about when the server has several
/// accounts: the name goes in front of the title and the link opens that
/// account. [label] returns null while there is only one account.
class LabeledNotifier implements Notifier {
  final Notifier inner;
  final ({String name, String id})? Function() label;

  LabeledNotifier(this.inner, this.label);

  @override
  String get description => inner.description;

  @override
  bool get delivers => inner.delivers;

  @override
  Future<void> send(AppNotification notification) {
    final l = label();
    if (l == null) return inner.send(notification);
    final path = notification.clickPath;
    return inner.send(
      AppNotification(
        title: '${l.name}: ${notification.title}',
        message: notification.message,
        priority: notification.priority,
        clickPath: path == null
            ? null
            : '$path${path.contains('?') ? '&' : '?'}konto=${l.id}',
      ),
    );
  }
}

class NotifyException implements Exception {
  final String message;

  const NotifyException(this.message);

  @override
  String toString() => 'NotifyException: $message';
}
