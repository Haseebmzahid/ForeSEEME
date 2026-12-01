import 'package:fyp_foreseeme/core/services/local_notification_service.dart';
import 'package:fyp_foreseeme/features/alerts/data/repositories/local_reminder_inbox.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/notification_content.dart';
import 'package:fyp_foreseeme/features/medication/domain/services/notification_scheduler.dart';
import 'medication_schedule_ledger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Wraps `LocalNotificationService`'s static calls behind the
/// `NotificationScheduler` interface — mirrors
/// `LocalNotificationAlertPresenter implements AlertPresenter` in
/// `features/alerts`. Reuses the plugin instance `LocalNotificationService`
/// already initialises; adds no new I/O of its own.
class LocalNotificationSchedulerAdapter
    implements NotificationScheduler, MedicationNotificationInventory {
  const LocalNotificationSchedulerAdapter();

  @override
  Future<List<MedicationPendingNotification>> pending() async =>
      (await LocalNotificationService.plugin.pendingNotificationRequests())
          .map((p) => MedicationPendingNotification(p.id, p.payload))
          .toList();

  @override
  Future<void> scheduleDaily({
    required int notificationId,
    required NotificationContent content,
    required DateTime time,
  }) async {
    final startedAt = DateTime.now();
    await LocalNotificationService.scheduleDailyWithContent(
      notificationId: notificationId,
      title: content.title,
      body: content.body,
      scheduledTime: time,
      payload: content.payload,
    );
    await _record(
      () => LocalReminderInbox.instance.register(
        id: notificationId,
        payload: content.payload,
        startedAt: startedAt,
      ),
    );
  }

  @override
  Future<void> scheduleOnce({
    required int notificationId,
    required NotificationContent content,
    required DateTime time,
  }) async {
    final startedAt = DateTime.now();
    await LocalNotificationService.scheduleOnce(
      notificationId: notificationId,
      title: content.title,
      body: content.body,
      scheduledTime: time,
      payload: content.payload,
    );
    if (time.isAfter(startedAt)) {
      await _record(
        () => LocalReminderInbox.instance.register(
          id: notificationId,
          payload: content.payload,
          startedAt: startedAt,
        ),
      );
    }
  }

  @override
  Future<void> showNow({
    required int notificationId,
    required NotificationContent content,
  }) async {
    final id = await MedicationImmediateIds.allocate(
      await SharedPreferences.getInstance(),
      content.identity ?? 'celebration:$notificationId:${content.payload}',
    );
    final startedAt = DateTime.now();
    await LocalNotificationService.showNow(
      notificationId: id,
      title: content.title,
      body: content.body,
      payload: content.payload,
    );
    final identity = content.identity;
    if (identity != null) {
      await _record(
        () => LocalReminderInbox.instance.register(
          id: id,
          payload: content.payload,
          immediateIdentity: identity,
          startedAt: startedAt,
        ),
      );
    }
  }

  @override
  Future<void> cancel(int notificationId) async {
    await LocalNotificationService.cancelNotification(notificationId);
    await _record(
      () => LocalReminderInbox.instance.cancel(notificationId, DateTime.now()),
    );
  }

  Future<void> _record(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (_) {
      // An inbox storage failure must not affect alarms or dose actions.
    }
  }
}
