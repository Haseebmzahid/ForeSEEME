// Riverpod assembles the inbox from remote alerts, local reminders and dose history.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/presentation/auth_providers.dart';
import '../../medication/domain/enums/medication_enums.dart';
import '../../medication/domain/models/adherence_log_model.dart';
import '../../medication/domain/services/dose_state_engine.dart';
import '../../medication/presentation/adherence_notifier.dart';
import '../../medication/presentation/services/medication_deep_link_router.dart';
import '../data/repositories/local_reminder_inbox.dart';
import '../domain/models/inbox_notification.dart';
import '../domain/models/user_alert.dart';
import 'alerts_providers.dart';
import 'services/alert_deep_link_router.dart';

final localReminderInboxProvider = Provider(
  (ref) => LocalReminderInbox.instance,
);
final inboxClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

final inboxUidProvider = Provider<String?>((ref) {
  final account = ref.watch(authStateProvider).asData?.value;
  return account?.emailVerified == true && account!.uid.isNotEmpty
      ? account.uid
      : null;
});

final inboxRemoteAlertsProvider = StreamProvider.autoDispose
    .family<List<UserAlertModel>, String>((ref, uid) {
      return ref.watch(userAlertsRepositoryProvider).watchAlerts(uid);
    });

const LocalReminderHistory _emptyHistory = (entries: [], pendingSnoozes: {});

final _localHistory = StreamProvider.autoDispose
    .family<LocalReminderHistory, String>((ref, uid) async* {
      try {
        yield* ref.watch(localReminderInboxProvider).watch(uid);
      } on MissingPluginException {
        yield _emptyHistory;
      }
    });

typedef _DoseQuery = ({String uid, DateTime start, DateTime end});
final _doseLogs = StreamProvider.autoDispose
    .family<List<AdherenceLogModel>, _DoseQuery>((ref, query) {
      return ref
          .watch(adherenceLogRepositoryProvider)
          .getLogsForDateRange(query.uid, query.start, query.end);
    });

class NotificationInbox {
  const NotificationInbox({
    this.uid,
    this.items = const [],
    this.loading = false,
    this.error,
  });

  final String? uid;
  final List<InboxNotification> items;
  final bool loading;
  final Object? error;
}

// Combine published alerts and device-side medication reminders for the signed-in user's inbox.
final notificationInboxProvider = Provider.autoDispose((ref) {
  final uid = ref.watch(inboxUidProvider);
  if (uid == null) {
    final auth = ref.watch(authStateProvider);
    return NotificationInbox(loading: auth.isLoading, error: auth.error);
  }
  // The UID is part of each provider key. During a session change there is
  // no previous-account value to render while either new stream is loading.
  final remote = ref.watch(inboxRemoteAlertsProvider(uid));
  final local = ref.watch(_localHistory(uid));
  final history = local.asData?.value ?? _emptyHistory;
  final days = [
    for (final entry in history.entries)
      if (entry.doseKey != null)
        DateTime.parse((jsonDecode(entry.doseKey!) as List)[1] as String),
  ]..sort();
  final logs = days.isEmpty
      ? const <AdherenceLogModel>[]
      : ref
                .watch(_doseLogs((uid: uid, start: days.first, end: days.last)))
                .asData
                ?.value ??
            const <AdherenceLogModel>[];
  final logged = {
    for (final log in logs)
      if (log.uid == uid)
        jsonEncode([
          log.medicationId,
          DoseStateEngine.dateOnly(log.date).toIso8601String(),
          log.scheduledTime,
        ]): log.status,
  };

  return NotificationInbox(
    uid: uid,
    items: mergeInbox([
      for (final alert in remote.asData?.value ?? const <UserAlertModel>[])
        _remoteItem(alert),
      for (final event in history.entries)
        InboxNotification(
          id: 'local:${event.id}',
          timestamp: event.timestamp,
          read: event.read,
          title: event.title,
          body: event.body,
          type: switch (event.kind) {
            'primary' ||
            'snooze' ||
            'motivational' ||
            'recovery' => InboxType.medicationReminder,
            _ => InboxType.medicationInsight,
          },
          route: MedicationDeepLinkRouter.resolve(event.category),
          doseStatus: switch (logged[event.doseKey]) {
            AdherenceStatus.taken => 'Taken',
            AdherenceStatus.missed => 'Dose closed',
            _ => null,
          },
          snoozedUntil: history.pendingSnoozes[event.doseKey],
        ),
    ]),
    loading: remote.isLoading || local.isLoading,
    error: remote.error ?? local.error,
  );
});

InboxNotification _remoteItem(UserAlertModel alert) {
  final type = switch (alert.category) {
    'weekly_report' => InboxType.weeklyReport,
    'system_update' => InboxType.systemUpdate,
    'respiratory' || 'cardiovascular' => InboxType.riskAlert,
    _ when alert.riskEstimateId.isNotEmpty => InboxType.riskAlert,
    _ => InboxType.other,
  };
  final route =
      AlertDeepLinkRouter.knownRoutes.contains(alert.deepLink) &&
          alert.deepLink != '/alerts'
      ? alert.deepLink
      : switch (type) {
          InboxType.riskAlert => '/risk-map',
          InboxType.weeklyReport => '/weekly-report',
          _ => null,
        };
  return InboxNotification(
    id: 'remote:${alert.id}',
    title: alert.title,
    body: alert.body,
    timestamp: alert.createdAt,
    read: alert.read,
    type: type,
    route: route,
    alert: alert,
  );
}

final notificationInboxCommandsProvider = Provider((ref) {
  bool current(String uid) => ref.read(inboxUidProvider) == uid;
  return (
    capture: (String uid) => ref
        .read(localReminderInboxProvider)
        .capture(uid, current: () => current(uid)),
    markRead: (String uid, InboxNotification item) async {
      if (!current(uid) || item.read) return;
      final alert = item.alert;
      if (alert != null) {
        await ref.read(userAlertsRepositoryProvider).markRead(uid, alert.id);
      } else {
        await ref
            .read(localReminderInboxProvider)
            .markRead(
              uid,
              id: item.id.substring('local:'.length),
              current: () => current(uid),
            );
      }
    },
    markAllRead: (String uid, {required bool includeLocal}) async {
      if (!current(uid)) return;
      await Future.wait([
        ref.read(userAlertsRepositoryProvider).markAllRead(uid),
        if (includeLocal)
          ref
              .read(localReminderInboxProvider)
              .markRead(uid, current: () => current(uid)),
      ]);
    },
    refresh: (String uid) {
      if (!current(uid)) return;
      ref.invalidate(inboxRemoteAlertsProvider(uid));
      ref.invalidate(_localHistory(uid));
    },
  );
});

/// Save available native deliveries on cold start and resume, independently
/// of the medication action handler.
final notificationInboxCaptureProvider = Provider<void>((ref) {
  void capture() {
    final uid = ref.read(inboxUidProvider);
    if (uid == null) return;
    unawaited(
      ref
          .read(notificationInboxCommandsProvider)
          .capture(uid)
          .catchError((Object _) {}),
    );
  }

  final observer = _InboxResumeObserver(capture);
  WidgetsBinding.instance.addObserver(observer);
  ref.onDispose(() => WidgetsBinding.instance.removeObserver(observer));
  ref.listen(inboxUidProvider, (_, _) => capture(), fireImmediately: true);
});

class _InboxResumeObserver extends WidgetsBindingObserver {
  _InboxResumeObserver(this.capture);
  final VoidCallback capture;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) capture();
  }
}
