import 'dart:async';
import 'dart:convert';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/features/alerts/data/repositories/local_reminder_inbox.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/inbox_notification.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/user_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/repositories/user_alerts_repository.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alert_inbox_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alerts_providers.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/notification_inbox_providers.dart';
import 'package:fyp_foreseeme/features/auth/domain/models/user_model.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_providers.dart';
import 'package:fyp_foreseeme/features/medication/data/repositories/firestore_adherence_log_repository.dart';
import 'package:fyp_foreseeme/features/medication/data/services/medication_schedule_ledger.dart';
import 'package:fyp_foreseeme/features/medication/domain/enums/medication_enums.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/adherence_log_model.dart';
import 'package:fyp_foreseeme/features/medication/domain/services/notification_identity.dart';
import 'package:fyp_foreseeme/features/medication/presentation/adherence_notifier.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

class OwnedAlerts implements UserAlertsRepository {
  final values = <String, List<UserAlertModel>>{};
  final watched = <String>[];
  final canceled = <String>[];
  final reads = <(String, String)>[];
  final _updates = StreamController<String>.broadcast();

  void replace(String uid, List<UserAlertModel> alerts) {
    values[uid] = alerts;
    _updates.add(uid);
  }

  @override
  Stream<List<UserAlertModel>> watchAlerts(
    String uid, {
    bool serverOnly = false,
  }) => Stream.multi((sink) {
    watched.add(uid);
    sink.add(values[uid] ?? []);
    final sub = _updates.stream
        .where((owner) => owner == uid)
        .listen((_) => sink.add(values[uid] ?? []));
    sink.onCancel = () async {
      canceled.add(uid);
      await sub.cancel();
    };
  });

  @override
  Future<List<UserAlertModel>> fetchRecentAlerts(String uid) async => [];

  @override
  Future<UserAlertModel?> getAlert(String uid, String alertId) async => null;

  @override
  Future<UserAlertModel?> getAlertForPush(String uid, String pushId) async =>
      null;

  @override
  Future<void> markRead(String uid, String alertId) async {
    reads.add((uid, alertId));
    replace(uid, [
      for (final alert in values[uid] ?? <UserAlertModel>[])
        if (alert.id == alertId)
          UserAlertModel.fromJson(alert.id, {...alert.toJson(), 'read': true})
        else
          alert,
    ]);
  }

  @override
  Future<void> markAllRead(String uid) async {
    for (final alert in values[uid] ?? <UserAlertModel>[]) {
      if (!alert.read) await markRead(uid, alert.id);
    }
  }

  Future<void> close() => _updates.close();
}

class RecordingLocalInbox extends LocalReminderInbox {
  RecordingLocalInbox(super.preferences);

  final reads = <(String, String?)>[];

  @override
  Future<void> markRead(
    String uid, {
    String? id,
    required bool Function() current,
  }) {
    reads.add((uid, id));
    return super.markRead(uid, id: id, current: current);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final day = DateTime(2026, 6, 30);
  final due = DateTime(2026, 6, 30, 10);
  final now = due.add(const Duration(minutes: 10));
  const channel = MethodChannel('fyp_foreseeme/medication_delivery');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late SharedPreferences prefs;
  late RecordingLocalInbox store;
  late OwnedAlerts alerts;
  late FirestoreAdherenceLogRepository adherence;

  UserModel account(String uid, {bool verified = true}) => UserModel(
    uid: uid,
    email: '$uid@example.test',
    emailVerified: verified,
    createdAt: day,
  );

  UserAlertModel remote(
    String id,
    String title,
    DateTime? time, {
    String category = 'respiratory',
    String route = '/resources',
  }) => UserAlertModel.fromJson(id, {
    'title': title,
    'body': 'Notification details for Lahore.',
    'category': category,
    'riskLevel': 'High',
    'city': 'Lahore',
    'createdAt': time?.toIso8601String() ?? 'invalid',
    'deepLink': route,
    'disease': 'Smog',
  });

  String payload(String uid, {String kind = 'primary', DateTime? at}) =>
      jsonEncode({
        'owner': 'medication_v1',
        'uid': uid,
        'category': 'action',
        'identity': medicationEventKey(
          uid,
          kind,
          'med',
          '0',
          kind == 'primary' ? 'daily' : due.toIso8601String(),
        ),
        'time': (at ?? due).toIso8601String(),
        'daily': kind == 'primary',
      });

  Future<void> register(String uid, int id, {DateTime? start}) =>
      store.register(
        id: id,
        payload: payload(uid),
        startedAt: start ?? due.subtract(const Duration(minutes: 15)),
      );

  PostedMedicationNotification delivery(
    int id,
    String title, {
    DateTime? time,
    bool opened = false,
    String? nativePayload,
  }) => PostedMedicationNotification(
    id: id,
    postedAt: time ?? due,
    title: title,
    body: 'Your scheduled medication is due.',
    opened: opened,
    payload: nativePayload,
  );

  ProviderContainer containerWith(Stream<UserModel?> auth) => ProviderContainer(
    overrides: [
      authStateProvider.overrideWith((ref) => auth),
      userAlertsRepositoryProvider.overrideWithValue(alerts),
      localReminderInboxProvider.overrideWithValue(store),
      adherenceLogRepositoryProvider.overrideWithValue(adherence),
      inboxClockProvider.overrideWithValue(() => now),
    ],
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    store = RecordingLocalInbox(() async => prefs);
    alerts = OwnedAlerts();
    adherence = FirestoreAdherenceLogRepository(
      firestore: FakeFirebaseFirestore(),
    );
    messenger.setMockMethodCallHandler(channel, (_) async => []);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await alerts.close();
  });

  test(
    'native delivery is required and persists once per recurring occurrence',
    () async {
      await register('alice', -20);
      expect((await store.watch('alice').first).entries, isEmpty);
      final post = due.add(const Duration(seconds: 8));
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'deliveredNotifications');
        return [
          {
            'id': -20,
            'postedAt': post.millisecondsSinceEpoch,
            'title': 'Morning reminder',
            'body': 'Check your dose.',
          },
        ];
      });
      await store.capture('alice', current: () => true);
      await store.capture('alice', current: () => true);
      final restarted = LocalReminderInbox(() async => prefs);
      final event = (await restarted.watch('alice').first).entries.single;
      expect(event.timestamp, post);
      expect(event.read, isFalse);
      await store.record('alice', [
        delivery(-20, 'Morning reminder', time: post, opened: true),
        delivery(-20, 'Next morning', time: due.add(const Duration(days: 1))),
      ], current: () => true);
      final history = (await restarted.watch('alice').first).entries;
      expect(history.map((entry) => entry.title), [
        'Next morning',
        'Morning reminder',
      ]);
      expect(history.last.read, isTrue);
      await store.markRead('alice', id: history.first.id, current: () => true);
      expect((await restarted.watch('alice').first).entries.first.read, isTrue);
    },
  );

  test(
    'reused OS IDs and delayed capture cannot cross account ownership',
    () async {
      await register('alice', -20);
      await store.cancel(-20, due.add(const Duration(minutes: 1)));
      await register('bob', -20, start: due.add(const Duration(minutes: 2)));
      final old = delivery(-20, 'Alice reminder');
      final wrongPayload = delivery(
        -20,
        'Wrong native owner',
        time: due.add(const Duration(minutes: 3)),
        nativePayload: payload('alice'),
      );
      final newDelivery = delivery(
        -20,
        'Bob reminder',
        time: now,
        nativePayload: payload('bob'),
      );
      await store.record('bob', [
        old,
        wrongPayload,
        newDelivery,
      ], current: () => false);
      expect((await store.watch('bob').first).entries, isEmpty);
      await store.record('bob', [
        old,
        wrongPayload,
        newDelivery,
      ], current: () => true);
      await store.record('alice', [old, newDelivery], current: () => true);
      expect(
        (await store.watch('alice').first).entries.single.title,
        'Alice reminder',
      );
      expect(
        (await store.watch('bob').first).entries.single.title,
        'Bob reminder',
      );
    },
  );

  test(
    'Android corroborates an ID against the current scheduler owner',
    () async {
      await register('alice', -20);
      final post = PostedMedicationNotification(
        id: -20,
        postedAt: due,
        title: 'Device alarm',
        body: 'Details',
        android: true,
      );
      final alice = medicationEventKey('alice', 'primary', 'med', '0', 'daily');
      final bob = medicationEventKey('bob', 'primary', 'med', '0', 'daily');
      await prefs.setString(
        MedicationScheduleLedger.storageKey,
        jsonEncode({
          bob: {'id': -20, 'uid': 'bob'},
        }),
      );
      await store.record('alice', [post], current: () => true);
      expect((await store.watch('alice').first).entries, isEmpty);
      await prefs.setString(
        MedicationScheduleLedger.storageKey,
        jsonEncode({
          alice: {'id': -20, 'uid': 'alice'},
        }),
      );
      await store.record('alice', [post], current: () => true);
      expect(
        (await store.watch('alice').first).entries.single.title,
        'Device alarm',
      );
    },
  );

  test(
    'merge uses timestamps, keeps original read state, and puts undated items last',
    () {
      InboxNotification row(String id, DateTime? date, {bool read = false}) =>
          InboxNotification(
            id: id,
            type: InboxType.riskAlert,
            title: id,
            body: '',
            timestamp: date,
            read: read,
            route: '/risk-map',
          );
      final result = mergeInbox([
        row('undated', null),
        row('older', due),
        row('newer', now),
        row('older', due, read: true),
      ]);
      expect(result.map((item) => item.id), ['newer', 'older', 'undated']);
      expect(result[1].read, isTrue);
      expect(inboxTimeLabel(due, now), '10m ago');
      expect(inboxTimeLabel(null, now), 'Time unavailable');
      expect(inboxTimeLabel(due, due), 'Just now');
      expect(inboxTimeLabel(now, due), 'Time unavailable');
    },
  );

  testWidgets(
    'categories, timestamps, available destinations and local read state',
    (tester) async {
      alerts.values['alice'] = [
        remote(
          'weekly',
          'Weekly digest',
          now,
          category: 'weekly_report',
          route: '/weekly-report',
        ),
        remote(
          'r1',
          'Risk alert from Lahore',
          due.subtract(const Duration(hours: 1)),
        ),
        remote('r2', 'Undated alert', null, route: 'https://invalid.example'),
      ];
      await tester.runAsync(() async {
        await register('alice', -20);
        await store.record('alice', [
          delivery(-20, 'Morning reminder'),
        ], current: () => true);
      });
      final container = containerWith(Stream.value(account('alice')));
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const AlertInboxScreen()),
          for (final route in [
            '/resources',
            '/weekly-report',
            '/check-in',
            '/risk-map',
          ])
            GoRoute(
              path: route,
              builder: (_, _) => Scaffold(body: Text('Reached $route')),
            ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      final all = container.read(notificationInboxProvider);
      expect(all.items.map((item) => item.type), [
        InboxType.weeklyReport,
        InboxType.medicationReminder,
        InboxType.riskAlert,
        InboxType.riskAlert,
      ]);
      expect(all.items.last.route, '/risk-map');
      expect(all.items.last.timestamp, isNull);
      expect(
        tester.getTopLeft(find.text('Weekly digest')).dy,
        lessThan(tester.getTopLeft(find.text('Morning reminder')).dy),
      );
      expect(find.text('Medication reminder · 10m ago'), findsOneWidget);

      await tester.tap(find.widgetWithText(Tab, 'Alerts'));
      await tester.pumpAndSettle();
      expect(find.text('Weekly digest'), findsNothing);
      expect(find.text('Morning reminder'), findsNothing);
      await tester.tap(find.text('Risk alert from Lahore'));
      await tester.pumpAndSettle();
      expect(find.text('Reached /resources'), findsOneWidget);
      expect(alerts.reads, [('alice', 'r1')]);
      router.go('/');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(Tab, 'Reminders'));
      await tester.pumpAndSettle();
      expect(find.text('Risk alert from Lahore'), findsNothing);
      await tester.tap(find.text('Morning reminder'));
      await tester.pumpAndSettle();
      expect(find.text('Reached /check-in'), findsOneWidget);
      expect(store.reads, [
        ('alice', all.items[1].id.substring('local:'.length)),
      ]);
      expect(alerts.watched.toSet(), {'alice'});
    },
  );

  testWidgets(
    'account switch and sign-out clear both sources before rendering again',
    (tester) async {
      final auth = StreamController<UserModel?>();
      addTearDown(auth.close);
      alerts.values['alice'] = [remote('same', 'Alice remote', due)];
      alerts.values['bob'] = [remote('same', 'Bob remote', now)];
      await tester.runAsync(() async {
        await register('alice', -20);
        await store.record('alice', [
          delivery(-20, 'Alice reminder'),
        ], current: () => true);
      });
      final container = containerWith(auth.stream);
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AlertInboxScreen()),
        ),
      );
      auth.add(account('alice'));
      await tester.pumpAndSettle();
      expect(find.text('Alice remote'), findsOneWidget);
      expect(find.text('Alice reminder'), findsOneWidget);
      final old = container.read(notificationInboxProvider).items.first;
      auth.add(account('bob'));
      await tester.pump();
      expect(container.read(inboxUidProvider), 'bob');
      await tester.pump();
      expect(find.text('Alice remote'), findsNothing);
      expect(find.text('Alice reminder'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('Bob remote'), findsOneWidget);
      await container
          .read(notificationInboxCommandsProvider)
          .markRead('alice', old);
      expect(alerts.reads, isEmpty);
      expect(alerts.canceled, contains('alice'));
      await tester.tap(find.widgetWithText(Tab, 'Reminders'));
      await tester.pumpAndSettle();
      expect(find.text('No reminders yet'), findsOneWidget);
      auth.add(null);
      await tester.pumpAndSettle();
      expect(container.read(notificationInboxProvider).items, isEmpty);
      expect(alerts.canceled, contains('bob'));
      auth.add(account('alice', verified: false));
      await tester.pumpAndSettle();
      expect(container.read(notificationInboxProvider).uid, isNull);
      expect(alerts.watched, ['alice', 'bob']);
    },
  );

  testWidgets(
    'adherence and snooze state come from the existing dose and alarm',
    (tester) async {
      await tester.runAsync(() async {
        await register('alice', -20);
        await store.record('alice', [
          delivery(-20, 'Morning reminder'),
        ], current: () => true);
        final deliveryTime = now.add(const Duration(minutes: 10));
        await store.register(
          id: -21,
          payload: payload('alice', kind: 'snooze', at: deliveryTime),
          startedAt: now,
        );
      });
      final container = containerWith(Stream.value(account('alice')));
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AlertInboxScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Snoozed until'), findsOneWidget);
      expect(container.read(notificationInboxProvider).items, hasLength(1));

      final log = AdherenceLogModel(
        id: AdherenceLogModel.doseId('med', day, '10:00'),
        uid: 'alice',
        medicationId: 'med',
        scheduledTime: '10:00',
        date: day,
        selectedDate: day,
        status: AdherenceStatus.taken,
      );
      await tester.runAsync(() async {
        await adherence.logDose(log);
        await store.cancel(-21, now.add(const Duration(minutes: 1)));
      });
      await tester.pumpAndSettle();
      expect(find.text('Taken'), findsOneWidget);
      expect(find.textContaining('Snoozed until'), findsNothing);
    },
  );
}
