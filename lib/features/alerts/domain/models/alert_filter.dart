import 'user_alert.dart';

/// The inbox's fixed filter set (Sprint 6A, S6A-06, Decision 1).
///
/// Risk severity and read-state filters sit alongside the notification
/// category tabs. The inbox applies severity only to risk alerts.
enum AlertFilter {
  all,
  unread,
  low,
  medium,
  high;

  /// Chip label, e.g. "All" / "Unread" / "High".
  String get label => switch (this) {
    AlertFilter.all => 'All',
    AlertFilter.unread => 'Unread',
    AlertFilter.low => 'Low',
    AlertFilter.medium => 'Medium',
    AlertFilter.high => 'High',
  };

  /// Whether [alert] belongs under this filter.
  ///
  /// Pure `data → bool` mapping, fully unit-testable without a widget.
  bool matches(UserAlertModel alert) => switch (this) {
    AlertFilter.all => true,
    AlertFilter.unread => !alert.read,
    AlertFilter.low => alert.riskLevel == 'Low',
    AlertFilter.medium => alert.riskLevel == 'Medium',
    AlertFilter.high => alert.riskLevel == 'High',
  };
}
