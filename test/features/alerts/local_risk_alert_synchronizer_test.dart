import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyp_foreseeme/features/alerts/domain/models/incoming_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/user_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/repositories/user_alerts_repository.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/services/fcm_message_handler.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/services/local_risk_alert_synchronizer.dart';

import 'fcm_message_handler_test.dart' show FakeMessaging, RecordingPresenter;

final _now = DateTime.utc(2026, 12, 9);

UserAlertModel _risk(
  String id, {
  DateTime? createdAt,
  bool read = false,
  String category = 'respiratory',
  String title = 'Air quality rising in Lahore',
}) => UserAlertModel(
  id: id,
  title: title,
  body: 'High smog risk. Limit outdoor exertion.',
  category: category,
  city: 'Lahore',
  riskLevel: 'High',
  disease: 'Smog',
  recommendation: null,
  deepLink: '/resources',
  riskEstimateId: 'estimate',
  createdAt: createdAt ?? _now,
  read: read,
  readAt: null,
);

class _Repository implements UserAlertsRepository {
  final streams = <String, StreamController<List<UserAlertModel>>>{};
  final recent = <String, List<UserAlertModel>>{};
  final pushes = <String, UserAlertModel>{};
  Completer<List<UserAlertModel>>? pendingFetch;
  Completer<UserAlertModel?>? pendingPush;

  @override
  Stream<List<UserAlertModel>> watchAlerts(
    String uid, {
    bool serverOnly = false,
  }) {
    expect(serverOnly, isTrue);
    return streams.putIfAbsent(uid, () => StreamController.broadcast()).stream;
  }

  @override
  Future<List<UserAlertModel>> fetchRecentAlerts(String uid) async =>
      await pendingFetch?.future ?? recent[uid] ?? [];

  @override
  Future<UserAlertModel?> getAlertForPush(String uid, String pushId) async =>
      await pendingPush?.future ?? pushes[pushId];

  @override
  Future<UserAlertModel?> getAlert(String uid, String alertId) async => null;

  @override
  Future<void> markRead(String uid, String alertId) async {}

  @override
  Future<void> markAllRead(String uid) async {}
}

class _Presenter extends RecordingPresenter {
  bool fail = false;

  @override
  Future<void> showForegroundAlert(IncomingAlert alert) async {
    if (fail) throw StateError('Test presentation failure');
    await super.showForegroundAlert(alert);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Repository repo;
  late _Presenter presenter;
  late SharedPreferences prefs;
  late LocalRiskAlertSynchronizer sync;
  late List<int> cancelled;
  late String? uid;
  late bool allowed;

  LocalRiskAlertSynchronizer create() =>
      LocalRiskAlertSynchronizer(
          repository: repo,
          presenter: presenter,
          preferences: prefs,
          currentUid: () => uid,
          canPost: () async => allowed,
          cancel: (id) async => cancelled.add(id),
          clock: () => _now,
        )
        ..setSession(uid)
        ..setActive(true);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    repo = _Repository();
    presenter = _Presenter();
    cancelled = [];
    uid = 'a';
    allowed = true;
    sync = create();
    await pumpEventQueue();
  });

  tearDown(() async {
    sync.dispose();
    for (final stream in repo.streams.values) {
      await stream.close();
    }
  });

  test(
    'shows personalized copy once across repeated snapshots and restart',
    () async {
      final alert = _risk('risk');
      repo.streams['a']!.add([alert]);
      repo.streams['a']!.add([alert]);
      await pumpEventQueue();
      expect(presenter.shown.single.title, alert.title);
      expect(presenter.shown.single.body, alert.body);
      expect(presenter.shown.single.data, {
        'recipientUid': 'a',
        'alertId': 'risk',
        'firestoreItem': '1',
      });
      expect(prefs.getKeys(), hasLength(1));

      sync.dispose();
      await prefs.reload();
      repo.recent['a'] = [alert];
      sync = create();
      await pumpEventQueue();
      expect(presenter.shown, hasLength(1));
    },
  );

  test(
    'resume fetches missed unread risk and skips old or invalid items',
    () async {
      sync.setActive(false);
      expect(repo.streams['a']!.hasListener, isFalse);
      repo.recent['a'] = [
        _risk('fresh'),
        _risk('read', read: true),
        _risk('old', createdAt: _now.subtract(const Duration(days: 2))),
        _risk('weekly', category: 'weekly_report'),
        _risk('missing-title', title: ' '),
        _risk(''),
      ];
      sync.setActive(true);
      await pumpEventQueue();
      expect(presenter.shown.single.data['alertId'], 'fresh');
    },
  );

  test(
    'denial and a failed presentation leave the alert eligible for retry',
    () async {
      repo.recent['a'] = [_risk('risk')];
      allowed = false;
      await sync.refresh();
      expect(prefs.getKeys(), isEmpty);

      allowed = true;
      presenter.fail = true;
      await sync.refresh();
      expect(prefs.getKeys(), isEmpty);
      presenter.fail = false;
      await sync.refresh();
      expect(presenter.shown, hasLength(1));
      expect(prefs.getKeys(), hasLength(1));
    },
  );

  test(
    'logout cancels A, ignores its pending fetch and starts B with its own ledger',
    () async {
      final alert = _risk('same-id');
      repo.streams['a']!.add([alert]);
      await pumpEventQueue();
      final first = presenter.shown.single;
      final gate = Completer<List<UserAlertModel>>();
      repo.pendingFetch = gate;
      final inFlight = sync.refresh();

      uid = null;
      sync.setSession(null);
      expect(repo.streams['a']!.hasListener, isFalse);
      await pumpEventQueue();
      expect(cancelled, [first.notificationId]);

      uid = 'b';
      sync.setSession('b');
      repo.pendingFetch = null;
      repo.streams['b']!.add([alert]);
      gate.complete([_risk('private-to-a')]);
      await inFlight;
      await pumpEventQueue();
      expect(presenter.shown.map((item) => item.data['recipientUid']), [
        'a',
        'b',
      ]);
      expect(presenter.shown.last.notificationId, isNot(first.notificationId));
      expect(prefs.getKeys(), hasLength(2));
    },
  );

  const riskPayloads = {
    'untyped legacy': <String, String>{},
    'typed notification': {'notificationType': IncomingAlert.riskAlertType},
    'old data-only': {'riskSync': '1'},
    'typed data-only': {
      'notificationType': IncomingAlert.riskAlertType,
      'riskSync': '1',
    },
  };

  Future<FakeMessaging> startMessaging() async {
    final messaging = FakeMessaging();
    final handler = FcmMessageHandler(
      messaging: messaging,
      presenter: presenter,
      navigate: (_) {},
      currentUid: () => uid,
      restoredUid: () async => uid,
      resolveInboxRoute: (_, _) async => null,
      syncForegroundRisk: sync.handlePush,
    );
    addTearDown(handler.dispose);
    await handler.start();
    return messaging;
  }

  for (final payload in riskPayloads.entries) {
    for (final firestoreFirst in [false, true]) {
      test(
        '${payload.key} lookup misses, Firestore first: $firestoreFirst',
        () async {
          final alert = _risk('firestore-id');
          final messaging = await startMessaging();
          final push = IncomingAlert(
            data: {
              'recipientUid': 'a',
              'alertId': 'opaque-push-id',
              ...payload.value,
            },
          );
          if (firestoreFirst) {
            repo.streams['a']!.add([alert]);
            await pumpEventQueue();
          }
          messaging.emitForeground(push);
          messaging.emitForeground(push);
          await pumpEventQueue();
          expect(presenter.shown, hasLength(firestoreFirst ? 1 : 0));
          expect(prefs.getKeys(), hasLength(firestoreFirst ? 1 : 0));

          repo.pushes['opaque-push-id'] = alert;
          repo.streams['a']!.add([alert]);
          messaging.emitForeground(push);
          messaging.emitForeground(push);
          await pumpEventQueue();
          expect(presenter.shown.single.data['alertId'], alert.id);
          expect(presenter.shown.single.title, alert.title);
        },
      );
    }

    test(
      '${payload.key} resolves before the snapshot and uses the same ledger',
      () async {
        final alert = _risk('firestore-id');
        final messaging = await startMessaging();
        repo.pushes['opaque-push-id'] = alert;
        final push = IncomingAlert(
          data: {
            'recipientUid': 'a',
            'alertId': 'opaque-push-id',
            ...payload.value,
          },
        );
        messaging.emitForeground(push);
        await pumpEventQueue();
        expect(presenter.shown.single.data['alertId'], alert.id);
        repo.streams['a']!.add([alert]);
        messaging.emitForeground(push);
        await pumpEventQueue();
        expect(presenter.shown, hasLength(1));
      },
    );
  }

  test(
    'a risk lookup completing after account switch cannot present',
    () async {
      final messaging = await startMessaging();
      final lookup = Completer<UserAlertModel?>();
      repo.pendingPush = lookup;
      messaging.emitForeground(
        const IncomingAlert(
          data: {
            'recipientUid': 'a',
            'notificationType': IncomingAlert.riskAlertType,
            'alertId': 'opaque-push-id',
          },
        ),
      );
      await pumpEventQueue();
      uid = 'b';
      sync.setSession('b');
      lookup.complete(_risk('firestore-id'));
      await pumpEventQueue();
      expect(presenter.shown, isEmpty);
      expect(prefs.getKeys(), isEmpty);
    },
  );

  test(
    'an untyped push resolved to a weekly item still displays neutral copy',
    () async {
      final messaging = await startMessaging();
      repo.pushes['weekly-id'] = _risk('weekly', category: 'weekly_report');
      messaging.emitForeground(
        const IncomingAlert(
          data: {'recipientUid': 'a', 'alertId': 'weekly-id'},
        ),
      );
      await pumpEventQueue();
      expect(presenter.shown.single.title, 'ForeSeeMe update');
      expect(prefs.getKeys(), isEmpty);
    },
  );
}
