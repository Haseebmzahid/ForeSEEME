/// A received push message, reduced to what in-app handling needs.
///
/// SDK-free (no firebase_messaging type leaks into presentation). [data] is the
/// engine's recipient UID and opaque inbox reference; [title]/[body] come
/// from the notification.
class IncomingAlert {
  static const riskAlertType = 'risk_alert';
  static const weeklyReportType = 'weekly_report';

  String? get notificationType => data['notificationType'];
  bool get isRiskPush =>
      notificationType == riskAlertType || data['riskSync'] == '1';
  final Map<String, String> data;
  final String? title;
  final String? body;
  final String? messageId;
  final int? notificationId;

  const IncomingAlert({
    required this.data,
    this.title,
    this.body,
    this.messageId,
    this.notificationId,
  });
}
