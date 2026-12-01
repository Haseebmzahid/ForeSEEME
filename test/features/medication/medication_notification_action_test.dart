import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/core/services/local_notification_service.dart';
import 'package:fyp_foreseeme/features/medication/data/repositories/firestore_adherence_log_repository.dart';
import 'package:fyp_foreseeme/features/medication/data/services/medication_schedule_ledger.dart';
import 'package:fyp_foreseeme/features/medication/domain/enums/medication_enums.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/adherence_log_model.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/medication_model.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/notification_content.dart';
import 'package:fyp_foreseeme/features/medication/domain/services/medication_notification_action.dart';
import 'package:fyp_foreseeme/features/medication/domain/services/notification_identity.dart';
import 'package:fyp_foreseeme/features/medication/presentation/notification_action_provider.dart';
import 'package:fyp_foreseeme/features/medication/presentation/services/medication_deep_link_router.dart';
import 'package:fyp_foreseeme/features/medication/presentation/services/medication_notification_action_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'medication_schedule_ledger_test.dart' show PlatformFake;

class FailingFirestore extends FakeFirebaseFirestore {
  @override
  Future<T> runTransaction<T>(
    TransactionHandler<T> transactionHandler, {
    Duration timeout = const Duration(seconds: 30),
    int maxAttempts = 5,
  }) async =>
      throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final date = DateTime(2026, 6, 30);
  final dose = DateTime(2026, 6, 30, 9);
  const key = 'med_2026-06-30_0900';
  final medication = MedicationModel(
    id: 'med',
    uid: 'alice',
    name: 'Fixture',
    dosage: '1',
    type: MedicationType.pill,
    frequency: MedicationFrequency.onceDaily,
    reminderTimes: const ['09:00'],
    isActive: true,
    createdAt: date.subtract(const Duration(days: 1)),
  );
  late DateTime now;
  late SharedPreferences preferences;
  late PlatformFake platform;
  late FakeFirebaseFirestore firestore;
  late DocumentReference<Map<String, dynamic>> medicationRef;
  late DocumentReference<Map<String, dynamic>> logRef;
  late FirestoreAdherenceLogRepository repository;
  late MedicationNotificationActionProcessor processor;
  late MedicationPendingNotification primary;
  late String? account;
  late DateTime? signedInAt;
  late Future<String?> Function() restore;
  late List<String> refreshed;

  MedicationScheduleLedger ledger() => MedicationScheduleLedger(
    preferences: preferences,
    platform: platform,
    inventory: platform,
    uid: 'alice',
    clock: () => now,
  );

  Future<void> addPrimary(MedicationScheduleLedger target) =>
      target.scheduleDaily(
        notificationId: -1,
        content: NotificationContent(
          category: NotificationCategory.action,
          title: 'Fixture',
          body: '',
          payload: 'action',
          identity: medicationEventKey('alice', 'primary', 'med', '0', 'daily'),
        ),
        time: dose,
      );

  Future<MedicationActionEvent?> parse(
    MedicationPendingNotification alarm,
    MedicationNotificationAction action,
    DateTime posted,
  ) => LocalNotificationService.parseMedicationAction(
    NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      id: alarm.id,
      actionId: action.id,
      payload: alarm.payload,
    ),
    () async => posted,
  );

  Future<MedicationActionFeedback> act(
    MedicationNotificationAction action, {
    MedicationPendingNotification? alarm,
    DateTime? posted,
  }) async => processor.process(
    (await parse(alarm ?? primary, action, posted ?? dose))!,
  );

  MedicationPendingNotification snoozed() =>
      platform.entries.values.singleWhere((alarm) => alarm.id != primary.id);

  setUp(() async {
    account = 'alice';
    signedInAt = dose.subtract(const Duration(days: 1));
    restore = () async => account;
    refreshed = [];
    now = dose.subtract(const Duration(minutes: 5));
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    platform = PlatformFake();
    final target = ledger();
    await addPrimary(target);
    await target.reconcile(() => true);
    primary = platform.entries.values.single;
    now = dose;
    firestore = FakeFirebaseFirestore();
    medicationRef = firestore.doc('users/alice/medications/med');
    logRef = firestore.doc('users/alice/adherence_logs/$key');
    await medicationRef.set(medication.toJson());
    repository = FirestoreAdherenceLogRepository(firestore: firestore);
    processor = MedicationNotificationActionProcessor(
      restoreVerifiedUid: () => restore(),
      sessionStartedAt: () async => signedInAt,
      isCurrent: (uid) => account == uid,
      ledgerFor: (_) => ledger(),
      resolveDose:
          ({
            required reminder,
            required dose,
            required clock,
            required accountIsCurrent,
            required markTaken,
          }) => repository.resolveReminderDose(
            reminder: reminder,
            dose: dose,
            clock: clock,
            accountIsCurrent: accountIsCurrent,
            markTaken: markTaken,
          ),
      refresh: (uid) async => refreshed.add(uid),
      queue: MedicationRefreshQueue(),
      clock: () => now,
    );
  });

  test('only owned primary and snooze identities produce platform actions', () {
    final details = LocalNotificationService.scheduledNotificationDetails(
      primary.payload!,
      daily: true,
    );
    expect(details.android!.channelId, 'medication_reminders');
    expect(details.android!.actions!.map((action) => action.id), [
      'medication.taken',
      'medication.snooze.10',
      'medication.snooze.menu',
    ]);
    expect(
      details.android!.actions!.every((action) => action.showsUserInterface),
      isTrue,
    );
    expect(details.iOS!.categoryIdentifier, 'medication-dose-v1');
    final darwin = LocalNotificationService.medicationActionCategory;
    expect(darwin.identifier, details.iOS!.categoryIdentifier);
    expect(darwin.actions.map((action) => action.identifier), [
      'medication.taken',
      'medication.snooze.10',
      'medication.snooze.20',
      'medication.snooze.30',
    ]);
    expect(
      darwin.actions.every(
        (action) =>
            action.options.contains(DarwinNotificationActionOption.foreground),
      ),
      isTrue,
    );
    final payload = jsonDecode(primary.payload!) as Map<String, dynamic>;
    for (final type in [
      'motivational',
      'recovery',
      'reflection',
      'coaching',
      'celebration',
    ]) {
      final other = LocalNotificationService.scheduledNotificationDetails(
        jsonEncode({
          ...payload,
          'identity': medicationEventKey('alice', type, 'med', '0', 'daily'),
          'daily': false,
        }),
        daily: false,
      );
      expect(other.android!.actions, isNull);
      expect(other.android!.channelId, 'medication_coaching');
      expect(other.iOS!.categoryIdentifier, isNull);
    }
    expect(
      LocalNotificationService.scheduledNotificationDetails(
        'action',
        daily: true,
      ).android!.actions,
      isNull,
    );
  });

  test('primary, snoozed and coaching copies omit medication details', () {
    final daily = jsonDecode(primary.payload!) as Map<String, dynamic>;
    for (final surface in [
      (daily: true, payload: primary.payload!),
      (daily: false, payload: jsonEncode({...daily, 'daily': false})),
      (daily: false, payload: jsonEncode({...daily, 'category': 'coaching'})),
    ]) {
      final copy = LocalNotificationService.medicationSurfaceCopy(
        'Time for PrivateMedication',
        'Your PrivateMedication is ready.',
        surface.payload,
        daily: surface.daily,
      );
      expect(copy.title, isNot(contains('PrivateMedication')));
      expect(copy.body, isNot(contains('PrivateMedication')));
      expect(copy.body, contains('Open ForeSeeMe'));
    }
  });

  test(
    'plugin response distinguishes body taps and unknown/invalid actions',
    () async {
      final normal = NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: primary.payload,
      );
      expect(
        MedicationDeepLinkRouter.resolve(
          LocalNotificationService.bodyTapPayload(normal),
        ),
        '/check-in',
      );
      expect(
        await LocalNotificationService.parseMedicationAction(
          normal,
          () async => dose,
        ),
        isNull,
      );
      final payload = jsonDecode(primary.payload!) as Map<String, dynamic>;
      for (final response in [
        (id: 'unknown', payload: primary.payload!),
        (id: 'medication.taken', payload: '{'),
        (
          id: 'medication.taken',
          payload: jsonEncode({...payload}..remove('uid')),
        ),
        (
          id: 'medication.taken',
          payload: '${LocalNotificationService.pushPayloadPrefix}{}',
        ),
      ]) {
        final unsupported = NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: primary.id,
          actionId: response.id,
          payload: response.payload,
        );
        expect(LocalNotificationService.bodyTapPayload(unsupported), isNull);
        expect(
          await LocalNotificationService.parseMedicationAction(
            unsupported,
            () async =>
                throw StateError('Invalid response performed native lookup'),
          ),
          isNull,
        );
      }
    },
  );

  test('typed Mark as Taken updates the Check-In document once', () async {
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.taken,
    );
    final record = (await logRef.get()).data()!;
    expect(record['uid'], 'alice');
    expect(record['scheduledTime'], '09:00');
    expect(record['date'], '2026-06-30');
    expect(record['status'], 'taken');
    expect(record['confirmedAt'], isA<Timestamp>());
    expect(record['timestamp'], isA<Timestamp>());
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.alreadyTaken,
    );
    expect((await logRef.get()).data(), record);

    final taken = AdherenceLogModel.fromJson(key, record);
    await repository.logDose(taken);
    await expectLater(
      repository.logDose(taken.copyWith(status: AdherenceStatus.missed)),
      throwsStateError,
    );
    expect((await logRef.get()).data(), record);
    expect(refreshed, ['alice', 'alice']);
  });

  for (final status in ['missed', 'skipped']) {
    test('an existing $status dose stays final', () async {
      await logRef.set({
        'status': status,
        'confirmedAt': Timestamp.fromDate(dose),
        'date': '2026-06-30',
      });
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.expired,
      );
      expect((await logRef.get()).data()!['status'], status);
    });
  }

  test(
    'uses native delivery to reject yesterday and apply the two-hour limit',
    () async {
      now = dose.add(const Duration(hours: 2));
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.expired,
      );
      now = dose.add(const Duration(days: 1));
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.expired,
      );
      expect((await logRef.get()).exists, isFalse);
      expect(
        await act(MedicationNotificationAction.taken, posted: now),
        MedicationActionFeedback.taken,
      );
      final next = firestore.doc(
        'users/alice/adherence_logs/med_2026-07-01_0900',
      );
      expect((await next.get()).data()!['status'], 'taken');
    },
  );

  test('unavailable medication and stale slot reject the action', () async {
    await medicationRef.update({'isActive': false});
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.unavailable,
    );
    await medicationRef.update({
      'isActive': true,
      'reminderTimes': ['09:05'],
    });
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.expired,
    );
    await medicationRef.delete();
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.unavailable,
    );
    expect((await logRef.get()).exists, isFalse);
  });

  test(
    'logged-out, switched, and unverified sessions cannot log doses',
    () async {
      for (final current in [null, 'bob']) {
        account = current;
        expect(
          await act(MedicationNotificationAction.taken),
          MedicationActionFeedback.accountChanged,
        );
        expect(
          await act(MedicationNotificationAction.snooze10),
          MedicationActionFeedback.accountChanged,
        );
      }
      account = 'alice';
      restore = () async => null;
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.accountChanged,
      );
      expect((await logRef.get()).exists, isFalse);
      expect(platform.entries.length, 1);
      expect(
        (await firestore.collection('users/bob/adherence_logs').get()).docs,
        isEmpty,
      );
    },
  );

  test(
    'a delivery from an earlier session for the same UID is rejected',
    () async {
      signedInAt = dose.add(const Duration(seconds: 1));
      now = dose.add(const Duration(minutes: 1));
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.accountChanged,
      );
      expect(
        await act(MedicationNotificationAction.snooze10),
        MedicationActionFeedback.accountChanged,
      );
      expect((await logRef.get()).exists, isFalse);
      expect(platform.entries.length, 1);
    },
  );

  test('offline transaction failure reports failure without refresh', () async {
    repository = FirestoreAdherenceLogRepository(firestore: FailingFirestore());
    expect(
      await act(MedicationNotificationAction.taken),
      MedicationActionFeedback.failed,
    );
    expect(refreshed, isEmpty);
  });

  test(
    'Android snooze chooser waits for verified ownership and uses selection time',
    () async {
      final event = (await parse(
        primary,
        MedicationNotificationAction.snoozeMenu,
        dose,
      ))!;
      account = 'bob';
      expect(
        await processor.process(
          event,
          chooseSnooze: () async {
            fail('Opened the chooser for the wrong account');
          },
        ),
        MedicationActionFeedback.accountChanged,
      );

      account = 'alice';
      expect(
        await processor.process(
          event,
          chooseSnooze: () async {
            now = now.add(const Duration(minutes: 2));
            return MedicationNotificationAction.snooze30;
          },
        ),
        MedicationActionFeedback.snoozed,
      );
      expect(
        platform.times[snoozed().id],
        dose.add(const Duration(minutes: 32)),
      );
    },
  );

  test('snooze cannot extend beyond the actionable window', () async {
    now = dose.add(const Duration(hours: 1, minutes: 45));
    expect(
      await act(MedicationNotificationAction.snooze20),
      MedicationActionFeedback.expired,
    );
    expect(platform.entries.keys, [primary.id]);
    expect((await logRef.get()).exists, isFalse);
  });

  test(
    'a delivered snooze can mark the original Check-In dose taken',
    () async {
      await act(MedicationNotificationAction.snooze10);
      final alarm = snoozed();
      now = platform.times[alarm.id]!;
      expect(
        await act(
          MedicationNotificationAction.taken,
          alarm: alarm,
          posted: now,
        ),
        MedicationActionFeedback.taken,
      );
      expect((await logRef.get()).data()!['scheduledTime'], '09:00');
      expect((await logRef.get()).data()!['status'], 'taken');
      expect(platform.entries.keys, [primary.id]);
    },
  );

  for (final action in [
    MedicationNotificationAction.snooze10,
    MedicationNotificationAction.snooze20,
    MedicationNotificationAction.snooze30,
  ]) {
    test(
      '${action.label} survives a new ledger and full reconciliation',
      () async {
        expect(await act(action), MedicationActionFeedback.snoozed);
        final alarm = snoozed();
        expect(alarm.id, isNot(primary.id));
        expect(await act(action), MedicationActionFeedback.alreadySnoozed);
        final delivery = now.add(Duration(minutes: action.minutes!));
        expect(platform.times[alarm.id], delivery);
        expect(platform.entries[primary.id], primary);
        expect((await logRef.get()).exists, isFalse);
        final payload = MedicationReminderPayload.parse(alarm.payload!)!;
        expect(payload.daily, isFalse);
        expect(payload.originalDose, dose);
        final details = LocalNotificationService.scheduledNotificationDetails(
          alarm.payload!,
          daily: false,
        );
        expect(details.android!.channelId, 'medication_reminders');
        expect(details.android!.actions, isNotEmpty);
        expect(details.iOS!.categoryIdentifier, 'medication-dose-v1');

        await platform.cancel(
          alarm.id,
        ); // Simulate interrupted OS registration.
        final restarted = ledger();
        await addPrimary(restarted);
        await restarted.pruneExpiredAndLegacy();
        await restarted.reconcileSnoozes(
          medications: [medication],
          logs: [],
          current: () => true,
        );
        await restarted.reconcile(() => true);
        expect(platform.entries[primary.id], isNotNull);
        expect(platform.entries[alarm.id]?.payload, alarm.payload);
        expect(platform.times[alarm.id], delivery);
      },
    );
  }

  test(
    'a delivered snooze can extend once and Taken cancels the replacement',
    () async {
      expect(
        await act(MedicationNotificationAction.snooze10),
        MedicationActionFeedback.snoozed,
      );
      final first = snoozed();
      now = platform.times[first.id]!;
      final delivered = now;
      expect(
        await act(
          MedicationNotificationAction.snooze20,
          alarm: first,
          posted: delivered,
        ),
        MedicationActionFeedback.snoozed,
      );
      expect(snoozed().id, first.id);
      expect(
        await act(
          MedicationNotificationAction.snooze20,
          alarm: first,
          posted: delivered,
        ),
        MedicationActionFeedback.expired,
      );
      expect(
        await act(MedicationNotificationAction.taken),
        MedicationActionFeedback.taken,
      );
      expect(platform.entries.keys, [primary.id]);
      expect(
        await act(
          MedicationNotificationAction.taken,
          alarm: first,
          posted: delivered,
        ),
        MedicationActionFeedback.expired,
      );
    },
  );

  for (final cause in [
    'archived',
    'deleted',
    'logged out',
    'completed from Check-In',
  ]) {
    test('$cause cancels a snoozed alarm', () async {
      await act(MedicationNotificationAction.snooze10);
      final alarm = snoozed();
      final owner = ledger();
      if (cause == 'archived') {
        await owner.cancelMedication('med');
      } else if (cause == 'logged out') {
        await owner.cancelSnoozesOutsideSession(null);
      } else {
        await owner.reconcileSnoozes(
          medications: cause == 'deleted' ? [] : [medication],
          logs: cause == 'deleted'
              ? []
              : [
                  AdherenceLogModel(
                    id: key,
                    medicationId: 'med',
                    uid: 'alice',
                    scheduledTime: '09:00',
                    date: date,
                    selectedDate: date,
                    status: AdherenceStatus.taken,
                  ),
                ],
          current: () => true,
        );
      }
      expect(platform.entries.containsKey(alarm.id), isFalse);
      if (cause != 'archived') expect(platform.entries[primary.id], primary);
    });
  }

  for (final cold in [false, true]) {
    test(
      '${cold ? 'cold' : 'live'} response waits for auth restoration',
      () async {
        final auth = Completer<String?>();
        restore = () => auth.future;
        final responses = StreamController<Future<MedicationActionEvent?>>();
        final event = await parse(
          primary,
          MedicationNotificationAction.taken,
          dose,
        );
        final outcomes = <MedicationActionFeedback>[];
        final handled = Completer<void>();
        final handler = MedicationNotificationActionHandler(
          responses: responses.stream,
          consumeLaunch: () async => cold ? event : null,
          process: (entry) async {
            outcomes.add(await processor.process(entry));
            handled.complete();
          },
        );
        handler.start();
        handler.start();
        responses.add(Future.value(event));
        expect((await logRef.get()).exists, isFalse);
        auth.complete('alice');
        await handled.future;
        await responses.close();
        await handler.launchWork;
        handler.dispose();
        expect(outcomes, [MedicationActionFeedback.taken]);
        expect((await logRef.get()).data()!['status'], 'taken');
      },
    );
  }
}
