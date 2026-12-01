import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/theme_provider.dart';
import '../../auth/presentation/auth_providers.dart';
import '../data/repositories/firestore_adherence_log_repository.dart';
import '../data/services/medication_schedule_ledger.dart';
import '../domain/services/medication_notification_action.dart';
import 'adherence_notifier.dart';
import 'notification_refresh_provider.dart';

enum MedicationActionFeedback {
  taken('Dose marked as taken.'),
  alreadyTaken('This dose was already recorded.'),
  snoozed('Reminder snoozed.'),
  alreadySnoozed('This reminder was already snoozed.'),
  expired('This reminder is no longer valid.'),
  unavailable('This medication is no longer available.'),
  accountChanged('Sign in to the account that scheduled this reminder.'),
  failed('Couldn’t complete this action. Please try again in Check-In.'),
  dismissed('');

  const MedicationActionFeedback(this.message);
  final String message;
}

typedef ResolveReminderDose =
    Future<ReminderDoseResult> Function({
      required MedicationReminderPayload reminder,
      required DateTime dose,
      required DateTime Function() clock,
      required bool Function() accountIsCurrent,
      required bool markTaken,
    });

class MedicationNotificationActionProcessor {
  MedicationNotificationActionProcessor({
    required this.restoreVerifiedUid,
    required this.sessionStartedAt,
    required this.isCurrent,
    required this.ledgerFor,
    required this.resolveDose,
    required this.refresh,
    required this.queue,
    required this.clock,
  });

  final Future<String?> Function() restoreVerifiedUid;
  final Future<DateTime?> Function() sessionStartedAt;
  final bool Function(String) isCurrent;
  final MedicationScheduleLedger? Function(String) ledgerFor;
  final ResolveReminderDose resolveDose;
  final Future<void> Function(String) refresh;
  final MedicationRefreshQueue queue;
  final DateTime Function() clock;

  Future<MedicationActionFeedback> process(
    MedicationActionEvent event, {
    Future<MedicationNotificationAction?> Function()? chooseSnooze,
  }) async {
    var requestedAt = clock();
    final reminder = MedicationReminderPayload.parse(event.payload);
    final dose = reminder?.doseForDelivery(event.deliveredAt);
    if (reminder == null ||
        dose == null ||
        event.deliveredAt!.isAfter(requestedAt)) {
      return MedicationActionFeedback.expired;
    }
    final uid = reminder.uid;
    bool current() => isCurrent(uid);
    var feedback = MedicationActionFeedback.expired;
    try {
      if (await restoreVerifiedUid() != uid || !current()) {
        return MedicationActionFeedback.accountChanged;
      }
      final signedInAt = await sessionStartedAt();
      if (signedInAt == null ||
          event.deliveredAt!.isBefore(signedInAt) ||
          !current()) {
        return MedicationActionFeedback.accountChanged;
      }
      var action = event.action;
      if (action == MedicationNotificationAction.snoozeMenu) {
        final choice = await chooseSnooze?.call();
        if (choice?.minutes == null) return MedicationActionFeedback.dismissed;
        action = choice!;
        requestedAt = clock();
      }
      await queue.runMutation(() async {
        if (!current() ||
            await sessionStartedAt() != signedInAt ||
            !current()) {
          feedback = MedicationActionFeedback.accountChanged;
          return;
        }
        final ledger = ledgerFor(uid);
        if (ledger == null ||
            !ledger.ownsReminder(reminder, event.notificationId)) {
          return;
        }
        final result = await resolveDose(
          reminder: reminder,
          dose: dose,
          clock: clock,
          accountIsCurrent: current,
          markTaken: action == MedicationNotificationAction.taken,
        );
        feedback = switch (result) {
          ReminderDoseResult.taken => MedicationActionFeedback.taken,
          ReminderDoseResult.alreadyTaken =>
            MedicationActionFeedback.alreadyTaken,
          ReminderDoseResult.unavailable =>
            MedicationActionFeedback.unavailable,
          ReminderDoseResult.expired => MedicationActionFeedback.expired,
          ReminderDoseResult.accountChanged =>
            MedicationActionFeedback.accountChanged,
          ReminderDoseResult.pending => MedicationActionFeedback.expired,
        };
        if (result == ReminderDoseResult.taken ||
            result == ReminderDoseResult.alreadyTaken) {
          await ledger.cancelSnooze(reminder, dose);
        } else if (result == ReminderDoseResult.pending) {
          if (!current()) {
            feedback = MedicationActionFeedback.accountChanged;
            return;
          }
          final target = requestedAt.add(Duration(minutes: action.minutes!));
          // Darwin calendar triggers work at second precision.
          final delivery = DateTime.fromMillisecondsSinceEpoch(
            (target.millisecondsSinceEpoch + 999) ~/ 1000 * 1000,
          );
          if (!delivery.isAfter(clock()) ||
              !canSnoozeMedicationDose(dose, delivery)) {
            return;
          }
          feedback =
              await ledger.snooze(
                source: reminder,
                dose: dose,
                delivery: delivery,
                current: current,
              )
              ? MedicationActionFeedback.snoozed
              : MedicationActionFeedback.alreadySnoozed;
        }
      });
    } catch (_) {
      // A local cancellation can fail after a successful Firestore commit.
      // Keep the committed result and let the normal refresh retry cleanup.
      if (feedback != MedicationActionFeedback.taken &&
          feedback != MedicationActionFeedback.alreadyTaken) {
        return current()
            ? MedicationActionFeedback.failed
            : MedicationActionFeedback.accountChanged;
      }
    }
    if (feedback == MedicationActionFeedback.taken ||
        feedback == MedicationActionFeedback.alreadyTaken) {
      if (current()) unawaited(refresh(uid));
    }
    return feedback;
  }
}

final medicationNotificationActionProvider = Provider((ref) {
  final repository = ref.read(adherenceLogRepositoryProvider);
  final clock = ref.read(medicationNotificationClockProvider);
  return MedicationNotificationActionProcessor(
    restoreVerifiedUid: () async {
      final user = await ref.read(authStateProvider.future);
      return user?.emailVerified == true ? user!.uid : null;
    },
    sessionStartedAt: () async {
      final user = FirebaseAuth.instance.currentUser;
      return (await user?.getIdTokenResult())?.authTime;
    },
    isCurrent: (uid) {
      final restored = ref.read(authStateProvider).asData?.value;
      final firebase = FirebaseAuth.instance.currentUser;
      return restored?.uid == uid &&
          restored?.emailVerified == true &&
          firebase?.uid == uid &&
          firebase?.emailVerified == true;
    },
    ledgerFor: (uid) {
      final platform = ref.read(notificationSchedulerProvider);
      if (platform is! MedicationNotificationInventory) return null;
      return MedicationScheduleLedger(
        preferences: ref.read(sharedPreferencesProvider),
        platform: platform,
        inventory: platform as MedicationNotificationInventory,
        uid: uid,
        clock: clock,
      );
    },
    resolveDose:
        ({
          required reminder,
          required dose,
          required clock,
          required accountIsCurrent,
          required markTaken,
        }) {
          if (repository is! FirestoreAdherenceLogRepository) {
            throw StateError(
              'The adherence repository cannot resolve a reminder.',
            );
          }
          return repository.resolveReminderDose(
            reminder: reminder,
            dose: dose,
            clock: clock,
            accountIsCurrent: accountIsCurrent,
            markTaken: markTaken,
          );
        },
    refresh: (uid) => refreshMedicationNotifications(ref.container, uid),
    queue: ref.read(medicationRefreshQueueProvider),
    clock: clock,
  );
});

/// Regular reminders retain their existing ownership lifecycle. Extra one-off
/// snoozes are removed when their account is no longer active.
final medicationSnoozeSessionProvider = Provider<void>((ref) {
  ref.listen(authStateProvider, (previous, next) {
    next.whenData((user) {
      final uid = user?.uid;
      unawaited(
        ref
            .read(medicationRefreshQueueProvider)
            .runMutation(() async {
              if (ref.read(authStateProvider).asData?.value?.uid != uid) return;
              final platform = ref.read(notificationSchedulerProvider);
              if (platform is! MedicationNotificationInventory) return;
              await MedicationScheduleLedger(
                preferences: ref.read(sharedPreferencesProvider),
                platform: platform,
                inventory: platform as MedicationNotificationInventory,
                uid: uid ?? '',
                clock: ref.read(medicationNotificationClockProvider),
              ).cancelSnoozesOutsideSession(uid);
            })
            .catchError((Object _) {}),
      );
    });
  }, fireImmediately: true);
});
