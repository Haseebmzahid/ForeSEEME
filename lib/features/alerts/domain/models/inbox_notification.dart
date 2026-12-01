import 'user_alert.dart';

enum InboxCategory {
  all('All'),
  alerts('Alerts'),
  reminders('Reminders');

  const InboxCategory(this.label);
  final String label;

  bool includes(InboxNotification item) => switch (this) {
    all => true,
    alerts => switch (item.type) {
      InboxType.riskAlert || InboxType.systemUpdate => true,
      _ => false,
    },
    reminders => item.type == InboxType.medicationReminder,
  };
}

enum InboxType {
  riskAlert('Risk alert'),
  systemUpdate('System update'),
  weeklyReport('Weekly report'),
  medicationReminder('Medication reminder'),
  medicationInsight('Medication insight'),
  other('Notification');

  const InboxType(this.label);
  final String label;
}

class InboxNotification {
  const InboxNotification({
    required this.id,
    required this.type,
    required this.title,
    required this.body,
    required this.timestamp,
    required this.read,
    required this.route,
    this.alert,
    this.doseStatus,
    this.snoozedUntil,
  });

  final String id;
  final InboxType type;
  final String title;
  final String body;
  final DateTime? timestamp;
  final bool read;
  final String? route;
  final UserAlertModel? alert;
  final String? doseStatus;
  final DateTime? snoozedUntil;
}

List<InboxNotification> mergeInbox(Iterable<InboxNotification> items) {
  final unique = <String, InboxNotification>{};
  for (final item in items) {
    final prior = unique[item.id];
    if (prior == null ||
        _compareInboxTime(item.timestamp, prior.timestamp) < 0 ||
        (item.timestamp == prior.timestamp && item.read)) {
      unique[item.id] = item;
    }
  }
  return unique.values.toList()..sort((a, b) {
    final order = _compareInboxTime(a.timestamp, b.timestamp);
    return order != 0 ? order : a.id.compareTo(b.id);
  });
}

int _compareInboxTime(DateTime? a, DateTime? b) {
  if (a == null) return b == null ? 0 : 1;
  return b == null ? -1 : b.compareTo(a);
}

String inboxTimeLabel(DateTime? timestamp, DateTime now) {
  if (timestamp == null) return 'Time unavailable';
  final elapsed = now.difference(timestamp);
  if (elapsed.isNegative) return 'Time unavailable';
  if (elapsed.inMinutes == 0) return 'Just now';
  if (elapsed.inHours == 0) return '${elapsed.inMinutes}m ago';
  if (elapsed.inDays == 0) return '${elapsed.inHours}h ago';
  return '${elapsed.inDays}d ago';
}
