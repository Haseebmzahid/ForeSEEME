import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyp_foreseeme/core/widgets/app_motion.dart';
import 'package:fyp_foreseeme/features/alerts/data/repositories/firestore_user_alerts_repository.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/user_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/repositories/user_alerts_repository.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alert_inbox_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alerts_providers.dart';
import 'package:fyp_foreseeme/features/auth/domain/models/user_model.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_providers.dart';

UserModel _user([String uid = 'u1']) => UserModel(
  uid: uid,
  email: 'a@b.com',
  createdAt: DateTime.utc(2026, 1, 1),
  emailVerified: true,
);

/// Builds a fully-populated inbox document body (frozen §4.2 shape).
Map<String, dynamic> _alertBody({
  required String title,
  required DateTime createdAt,
  bool read = false,
  String riskLevel = 'High',
  String deepLink = '/resources',
}) => {
  'title': title,
  'body': 'Air quality is rising.',
  'category': 'respiratory',
  'city': 'Lahore',
  'riskLevel': riskLevel,
  'disease': 'Smog',
  'recommendation': {
    'id': 'rec_air_respiratory',
    'text': 'Limit outdoor activity and keep windows closed.',
    'source': 'WHO',
    'sourceUrl': 'https://who.int',
  },
  'deepLink': deepLink,
  'riskEstimateId': 'Lahore_2026-06-30',
  'createdAt': Timestamp.fromDate(createdAt),
  'read': read,
  'readAt': null,
};

UserAlertModel _model({
  String id = 'a1',
  String title = 'Air quality rising in Lahore',
  bool read = false,
  String deepLink = '',
}) => UserAlertModel.fromJson(
  id,
  _alertBody(
    title: title,
    createdAt: DateTime.utc(2026, 6, 30),
    read: read,
    deepLink: deepLink,
  ),
);

/// In-memory inbox repo that records mark-read and re-emits the updated list.
class RecordingUserAlertsRepository implements UserAlertsRepository {
  @override
  Future<List<UserAlertModel>> fetchRecentAlerts(String uid) async => [];

  @override
  Future<UserAlertModel?> getAlert(String uid, String alertId) async => null;

  @override
  Future<UserAlertModel?> getAlertForPush(String uid, String pushId) async =>
      null;

  RecordingUserAlertsRepository(this._alerts);

  List<UserAlertModel> _alerts;
  final _controller = StreamController<List<UserAlertModel>>.broadcast();
  final List<String> markedRead = [];

  @override
  Stream<List<UserAlertModel>> watchAlerts(
    String uid, {
    bool serverOnly = false,
  }) async* {
    yield _alerts;
    yield* _controller.stream;
  }

  @override
  Future<void> markRead(String uid, String alertId) async {
    markedRead.add(alertId);
    _alerts = [
      for (final a in _alerts)
        if (a.id == alertId)
          UserAlertModel(
            id: a.id,
            title: a.title,
            body: a.body,
            category: a.category,
            city: a.city,
            riskLevel: a.riskLevel,
            disease: a.disease,
            recommendation: a.recommendation,
            deepLink: a.deepLink,
            riskEstimateId: a.riskEstimateId,
            createdAt: a.createdAt,
            read: true,
            readAt: DateTime.utc(2026, 6, 30, 12),
          )
        else
          a,
    ];
    _controller.add(_alerts);
  }

  @override
  Future<void> markAllRead(String uid) async {
    _alerts = [
      for (final a in _alerts)
        if (!a.read)
          UserAlertModel(
            id: a.id,
            title: a.title,
            body: a.body,
            category: a.category,
            city: a.city,
            riskLevel: a.riskLevel,
            disease: a.disease,
            recommendation: a.recommendation,
            deepLink: a.deepLink,
            riskEstimateId: a.riskEstimateId,
            createdAt: a.createdAt,
            read: true,
            readAt: DateTime.utc(2026, 6, 30, 12),
          )
        else
          a,
    ];
    markedAllRead++;
    _controller.add(_alerts);
  }

  int markedAllRead = 0;

  void dispose() => _controller.close();
}

void main() {
  group('UserAlertModel serialization', () {
    test('fromJson parses every field including nested recommendation', () {
      final m = UserAlertModel.fromJson(
        'u1__Lahore_2026-06-30__respiratory',
        _alertBody(
          title: 'Air quality rising in Lahore',
          createdAt: DateTime.utc(2026, 6, 30, 8),
        ),
      );

      expect(m.id, 'u1__Lahore_2026-06-30__respiratory');
      expect(m.title, 'Air quality rising in Lahore');
      expect(m.category, 'respiratory');
      expect(m.city, 'Lahore');
      expect(m.riskLevel, 'High');
      expect(m.deepLink, '/resources');
      expect(m.read, isFalse);
      expect(m.readAt, isNull);
      // Timestamp.toDate() yields a local DateTime; compare the instant.
      expect(
        m.createdAt!.isAtSameMomentAs(DateTime.utc(2026, 6, 30, 8)),
        isTrue,
      );
      expect(m.recommendation, isNotNull);
      expect(m.recommendation!.source, 'WHO');
      expect(m.recommendation!.id, 'rec_air_respiratory');
    });

    test('fromJson tolerates a missing recommendation and null timestamps', () {
      final m = UserAlertModel.fromJson('a2', {'title': 't', 'read': true});
      expect(m.recommendation, isNull);
      expect(m.createdAt, isNull);
      expect(m.read, isTrue);
    });

    test('toJson round-trips through fromJson', () {
      final original = _model(read: true);
      final restored = UserAlertModel.fromJson(original.id, original.toJson());
      expect(restored, original);
      expect(restored.recommendation, original.recommendation);
    });
  });

  group('FirestoreUserAlertsRepository', () {
    test(
      'streams valid announcements with scoped read state and withdrawal',
      () async {
        final firestore = FakeFirebaseFirestore();
        final items = firestore
            .collection('userAlerts')
            .doc('u1')
            .collection('items');
        final published = items.doc('system-update:published');
        final announcement = {
          'title': 'Service update',
          'body': 'See the updated resources.',
          'category': 'system_update',
          'deepLink': '/resources',
          'createdAt': Timestamp.fromDate(DateTime.utc(2026, 6, 30)),
          'read': false,
        };
        await published.set(announcement);
        await items.doc('system-update:invalid').set({
          ...announcement,
          'deepLink': 'https://example.com',
        });
        final repo = FirestoreUserAlertsRepository(firestore: firestore);
        expect((await repo.watchAlerts('u1').first).single.id, published.id);
        expect(await repo.watchAlerts('u2').first, isEmpty);
        await repo.markRead('u1', published.id);
        expect((await repo.watchAlerts('u1').first).single.read, isTrue);
        await published.delete();
        expect(await repo.watchAlerts('u1').first, isEmpty);
      },
    );

    test('watchAlerts streams the user\'s alerts newest first', () async {
      final firestore = FakeFirebaseFirestore();
      final items = firestore
          .collection('userAlerts')
          .doc('u1')
          .collection('items');
      await items
          .doc('older')
          .set(
            _alertBody(title: 'Older', createdAt: DateTime.utc(2026, 6, 28)),
          );
      await items
          .doc('newer')
          .set(
            _alertBody(title: 'Newer', createdAt: DateTime.utc(2026, 6, 30)),
          );

      final repo = FirestoreUserAlertsRepository(firestore: firestore);
      final alerts = await repo.watchAlerts('u1').first;

      expect(alerts.map((a) => a.title), ['Newer', 'Older']);
    });

    test('server reads safely skip malformed and missing documents', () async {
      final firestore = FakeFirebaseFirestore();
      final items = firestore.collection('userAlerts').doc('u1').collection('items');
      final body = _alertBody(title: 'Valid', createdAt: DateTime.utc(2026, 6, 30));
      await items.doc('valid').set(body);
      await items.doc('invalid').set({...body, 'title': 42});
      final repo = FirestoreUserAlertsRepository(firestore: firestore);

      expect((await repo.fetchRecentAlerts('u1')).single.id, 'valid');
      expect((await repo.getAlert('u1', 'valid'))?.id, 'valid');
      expect(await repo.getAlert('u1', 'invalid'), isNull);
      expect(await repo.getAlert('u1', 'missing'), isNull);
    });

    test('watchAlerts only returns the caller\'s own alerts', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore
          .collection('userAlerts')
          .doc('u1')
          .collection('items')
          .doc('mine')
          .set(_alertBody(title: 'Mine', createdAt: DateTime.utc(2026, 6, 30)));
      await firestore
          .collection('userAlerts')
          .doc('u2')
          .collection('items')
          .doc('theirs')
          .set(
            _alertBody(title: 'Theirs', createdAt: DateTime.utc(2026, 6, 30)),
          );

      final repo = FirestoreUserAlertsRepository(firestore: firestore);
      final alerts = await repo.watchAlerts('u1').first;

      expect(alerts.map((a) => a.title), ['Mine']);
    });

    test(
      'watchAlerts caps the window at 50, keeping only the newest '
      '(S6A-08)',
      () async {
        final firestore = FakeFirebaseFirestore();
        final items = firestore
            .collection('userAlerts')
            .doc('u1')
            .collection('items');

        // 55 alerts, one per day, oldest first — so doc "day0" is the oldest
        // and "day54" is the newest.
        for (var i = 0; i < 55; i++) {
          await items
              .doc('day$i')
              .set(
                _alertBody(
                  title: 'Alert $i',
                  createdAt: DateTime.utc(2026, 1, 1).add(Duration(days: i)),
                ),
              );
        }

        final repo = FirestoreUserAlertsRepository(firestore: firestore);
        final alerts = await repo.watchAlerts('u1').first;

        expect(alerts, hasLength(50));
        // Newest-first and capped: the 50 newest are days 5..54, so the
        // stream's first item is day54 and its last is day5 — the oldest
        // five (day0..day4) are excluded entirely, not just reordered.
        final titles = alerts.map((a) => a.title).toList();
        expect(titles.first, 'Alert 54');
        expect(titles.last, 'Alert 5');
        for (final excluded in ['Alert 0', 'Alert 1', 'Alert 4']) {
          expect(titles, isNot(contains(excluded)));
        }
      },
    );

    test('markRead persists read=true and a readAt timestamp', () async {
      final firestore = FakeFirebaseFirestore();
      final items = firestore
          .collection('userAlerts')
          .doc('u1')
          .collection('items');
      await items
          .doc('a1')
          .set(_alertBody(title: 'A', createdAt: DateTime.utc(2026, 6, 30)));

      final repo = FirestoreUserAlertsRepository(firestore: firestore);
      await repo.markRead('u1', 'a1');

      final doc = await items.doc('a1').get();
      expect(doc.data()!['read'], isTrue);
      expect(doc.data()!['readAt'], isNotNull);
    });

    test(
      'markAllRead marks every unread doc read and leaves read docs alone '
      '(S6A-02)',
      () async {
        final firestore = FakeFirebaseFirestore();
        final items = firestore
            .collection('userAlerts')
            .doc('u1')
            .collection('items');
        await items
            .doc('unread1')
            .set(
              _alertBody(
                title: 'Unread 1',
                createdAt: DateTime.utc(2026, 6, 28),
                read: false,
              ),
            );
        await items
            .doc('unread2')
            .set(
              _alertBody(
                title: 'Unread 2',
                createdAt: DateTime.utc(2026, 6, 29),
                read: false,
              ),
            );
        await items
            .doc('alreadyRead')
            .set(
              _alertBody(
                title: 'Already read',
                createdAt: DateTime.utc(2026, 6, 27),
                read: true,
              ),
            );

        final repo = FirestoreUserAlertsRepository(firestore: firestore);
        await repo.markAllRead('u1');

        final alerts = await repo.watchAlerts('u1').first;
        expect(alerts.every((a) => a.read), isTrue);
        expect(
          alerts.firstWhere((a) => a.id == 'unread1').readAt,
          isNotNull,
        );
        expect(
          alerts.firstWhere((a) => a.id == 'unread2').readAt,
          isNotNull,
        );
      },
    );

    test('markAllRead only touches the calling user\'s own alerts', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore
          .collection('userAlerts')
          .doc('u1')
          .collection('items')
          .doc('mine')
          .set(
            _alertBody(
              title: 'Mine',
              createdAt: DateTime.utc(2026, 6, 30),
              read: false,
            ),
          );
      await firestore
          .collection('userAlerts')
          .doc('u2')
          .collection('items')
          .doc('theirs')
          .set(
            _alertBody(
              title: 'Theirs',
              createdAt: DateTime.utc(2026, 6, 30),
              read: false,
            ),
          );

      final repo = FirestoreUserAlertsRepository(firestore: firestore);
      await repo.markAllRead('u1');

      final theirsDoc = await firestore
          .collection('userAlerts')
          .doc('u2')
          .collection('items')
          .doc('theirs')
          .get();
      expect(theirsDoc.data()!['read'], isFalse);
    });

    test('markAllRead is a no-op when nothing is unread', () async {
      final firestore = FakeFirebaseFirestore();
      final items = firestore
          .collection('userAlerts')
          .doc('u1')
          .collection('items');
      await items
          .doc('a1')
          .set(
            _alertBody(
              title: 'Already read',
              createdAt: DateTime.utc(2026, 6, 30),
              read: true,
            ),
          );

      final repo = FirestoreUserAlertsRepository(firestore: firestore);
      await repo.markAllRead('u1'); // must not throw on an empty batch

      final doc = await items.doc('a1').get();
      expect(doc.data()!['read'], isTrue);
    });
  });

  group('inbox providers', () {
    test('userAlertsStreamProvider is empty when signed out', () async {
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(null)),
        ],
      );
      addTearDown(container.dispose);
      container.listen(
        userAlertsStreamProvider,
        (_, _) {},
        fireImmediately: true,
      );

      final alerts = await container.read(userAlertsStreamProvider.future);
      expect(alerts, isEmpty);
    });

    test(
      'userAlertsStreamProvider streams the signed-in user\'s alerts',
      () async {
        final repo = RecordingUserAlertsRepository([_model(title: 'Hi')]);
        addTearDown(repo.dispose);

        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);
        container.listen(
          userAlertsStreamProvider,
          (_, _) {},
          fireImmediately: true,
        );

        final alerts = await container.read(userAlertsStreamProvider.future);
        expect(alerts.single.title, 'Hi');
      },
    );

    test('unreadAlertCountProvider counts only unread alerts', () async {
      final repo = RecordingUserAlertsRepository([
        _model(id: 'a1', read: false),
        _model(id: 'a2', read: true),
        _model(id: 'a3', read: false),
      ]);
      addTearDown(repo.dispose);

      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(_user())),
          userAlertsRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);
      container.listen(
        userAlertsStreamProvider,
        (_, _) {},
        fireImmediately: true,
      );

      // Resolve the stream first so the derived count sees data.
      await container.read(userAlertsStreamProvider.future);
      expect(container.read(unreadAlertCountProvider), 2);
    });

    test(
      'markAlertReadProvider marks the alert read via the repository',
      () async {
        final repo = RecordingUserAlertsRepository([_model(id: 'a1')]);
        addTearDown(repo.dispose);

        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);
        container.listen(
          userAlertsStreamProvider,
          (_, _) {},
          fireImmediately: true,
        );

        await container.read(userAlertsStreamProvider.future);
        await container.read(markAlertReadProvider)('a1');

        expect(repo.markedRead, ['a1']);
      },
    );

    test(
      'markAllAlertsReadProvider marks every alert read via the repository '
      '(S6A-02)',
      () async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', read: false),
          _model(id: 'a2', read: false),
        ]);
        addTearDown(repo.dispose);

        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);
        container.listen(
          userAlertsStreamProvider,
          (_, _) {},
          fireImmediately: true,
        );

        await container.read(userAlertsStreamProvider.future);
        await container.read(markAllAlertsReadProvider)();

        expect(repo.markedAllRead, 1);
        // Query the repository directly (a fresh subscription) rather than
        // re-reading userAlertsStreamProvider.future: the provider's cached
        // future can still reflect the pre-mutation snapshot for a
        // microtask, since the fake's stream update and Riverpod's rebuild
        // are both async. The repository itself is the source of truth here.
        final alerts = await repo.watchAlerts('u1').first;
        expect(alerts.every((a) => a.read), isTrue);
      },
    );

    test(
      'markAllAlertsReadProvider no-ops when signed out',
      () async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', read: false),
        ]);
        addTearDown(repo.dispose);

        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(null)),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await container.read(markAllAlertsReadProvider)();

        expect(repo.markedAllRead, 0);
      },
    );

  });

  group('AlertInboxScreen', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));
    Widget wrap(ProviderContainer container) => UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlertInboxScreen()),
    );

    testWidgets('renders the empty state when there are no alerts', (
      tester,
    ) async {
      final repo = RecordingUserAlertsRepository(const []);
      addTearDown(repo.dispose);
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(_user())),
          userAlertsRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(wrap(container));
      await tester.pumpAndSettle();

      expect(find.text('No alerts yet'), findsOneWidget);
    });

    testWidgets('lists delivered alerts with their cited source', (
      tester,
    ) async {
      final repo = RecordingUserAlertsRepository([
        _model(title: 'Air quality rising in Lahore'),
      ]);
      addTearDown(repo.dispose);
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(_user())),
          userAlertsRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(wrap(container));
      await tester.pumpAndSettle();

      expect(find.text('Air quality rising in Lahore'), findsOneWidget);
      expect(find.text('Source: WHO'), findsOneWidget);
      // Condition + disease caption (Sprint 6A, S6A-04).
      expect(find.text('Respiratory · Smog'), findsOneWidget);
    });

    testWidgets('tapping an alert marks it read', (tester) async {
      // deepLink '' is not a known route, so no navigation is attempted.
      final repo = RecordingUserAlertsRepository([
        _model(id: 'a1', title: 'Tap me', deepLink: ''),
      ]);
      addTearDown(repo.dispose);
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(_user())),
          userAlertsRepositoryProvider.overrideWithValue(repo),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(wrap(container));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Tap me'));
      await tester.pumpAndSettle();

      expect(repo.markedRead, ['a1']);
    });

    testWidgets(
      'unread tile exposes one structured semantics announcement (S6A-04)',
      (tester) async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', title: 'Air quality rising in Lahore', read: false),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        final handle = tester.ensureSemantics();
        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        expect(
          find.bySemanticsLabel(
            'Unread. High risk, Smog in Lahore. Air quality rising in Lahore',
          ),
          findsOneWidget,
        );
        handle.dispose();
      },
    );

    testWidgets(
      'read tile\'s semantics label omits "Unread" (S6A-04)',
      (tester) async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', title: 'Air quality rising in Lahore', read: true),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        final handle = tester.ensureSemantics();
        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        expect(
          find.bySemanticsLabel(
            'High risk, Smog in Lahore. Air quality rising in Lahore',
          ),
          findsOneWidget,
        );
        handle.dispose();
      },
    );

    testWidgets(
      'groups alerts under date headers, newest group first (S6A-05)',
      (tester) async {
        // Fixed, safely-in-the-past dates (2020) so the rendered headers are
        // deterministic absolute dates regardless of the real clock at test
        // time — "Today"/"Yesterday" boundary logic is covered directly by
        // alert_grouping_test.dart's injectable-clock unit tests.
        UserAlertModel alertOn(String id, DateTime day) => UserAlertModel(
          id: id,
          title: 'Alert $id',
          body: 'Body $id',
          category: 'respiratory',
          city: 'Lahore',
          riskLevel: 'High',
          disease: 'Smog',
          recommendation: null,
          deepLink: '',
          riskEstimateId: 'r_$id',
          createdAt: day,
          read: true,
          readAt: null,
        );

        final repo = RecordingUserAlertsRepository([
          alertOn('newer1', DateTime(2020, 3, 15, 9)),
          alertOn('newer2', DateTime(2020, 3, 15, 8)),
          alertOn('older1', DateTime(2020, 3, 10)),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        expect(find.text('MAR 15, 2020'), findsOneWidget);

        // Both headers render, in newest-first order (the March 15 group
        // above the March 10 group), and each alert appears under the right
        // one — verified via vertical position rather than tree structure,
        // since the list is a flat ListView.builder by design.
        final newerHeaderY = tester.getTopLeft(find.text('MAR 15, 2020')).dy;
        final newerTileY = tester.getTopLeft(find.text('Alert newer1')).dy;
        final list = find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        );
        await tester.scrollUntilVisible(
          find.text('Alert older1'),
          100,
          scrollable: list,
        );
        final olderHeaderY = tester.getTopLeft(find.text('MAR 10, 2020')).dy;
        final olderTileY = tester.getTopLeft(find.text('Alert older1')).dy;

        expect(newerHeaderY, lessThan(newerTileY));
        expect(olderHeaderY, lessThan(olderTileY));
      },
    );

    group('filter chips (S6A-06)', () {
      UserAlertModel alertWith({
        required String id,
        required String riskLevel,
        bool read = false,
      }) => UserAlertModel(
        id: id,
        title: 'Alert $id',
        body: 'Body $id',
        category: 'respiratory',
        city: 'Lahore',
        riskLevel: riskLevel,
        disease: 'Smog',
        recommendation: null,
        deepLink: '',
        riskEstimateId: 'r_$id',
        createdAt: DateTime(2026, 6, 30),
        read: read,
        readAt: null,
      );

      testWidgets('all five filter chips render', (tester) async {
        final repo = RecordingUserAlertsRepository([
          alertWith(id: 'a1', riskLevel: 'High'),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        for (final label in ['Any level', 'Unread', 'Low', 'Medium', 'High']) {
          expect(find.text(label), findsOneWidget);
        }
      });

      testWidgets('selecting "High" shows only High-risk tiles', (
        tester,
      ) async {
        final repo = RecordingUserAlertsRepository([
          alertWith(id: 'lowAlert', riskLevel: 'Low'),
          alertWith(id: 'medAlert', riskLevel: 'Medium'),
          alertWith(id: 'highAlert', riskLevel: 'High'),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        expect(find.text('Alert lowAlert'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Alert medAlert'),
          100,
          scrollable: find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        expect(find.text('Alert highAlert'), findsOneWidget);

        await tester.tap(find.text('High'));
        await tester.pumpAndSettle();

        expect(find.text('Alert lowAlert'), findsNothing);
        expect(find.text('Alert medAlert'), findsNothing);
        expect(find.text('Alert highAlert'), findsOneWidget);
      });

      testWidgets('selecting "Unread" hides read tiles', (tester) async {
        final repo = RecordingUserAlertsRepository([
          alertWith(id: 'readAlert', riskLevel: 'High', read: true),
          alertWith(id: 'unreadAlert', riskLevel: 'High', read: false),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Unread'));
        await tester.pumpAndSettle();

        expect(find.text('Alert readAlert'), findsNothing);
        expect(find.text('Alert unreadAlert'), findsOneWidget);
      });

      testWidgets(
        'a filter with no matches shows filtered-empty copy, distinct '
        'from true-empty',
        (tester) async {
          final repo = RecordingUserAlertsRepository([
            alertWith(id: 'highAlert', riskLevel: 'High'),
          ]);
          addTearDown(repo.dispose);
          final container = ProviderContainer(
            overrides: [
              authStateProvider.overrideWith((ref) => Stream.value(_user())),
              userAlertsRepositoryProvider.overrideWithValue(repo),
            ],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(wrap(container));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Low'));
          await tester.pumpAndSettle();

          expect(find.text('No alerts match this filter'), findsOneWidget);
          expect(find.text('No alerts yet'), findsNothing);
          // The chip row (and thus the ability to switch back to "All")
          // stays visible even when the filtered result is empty.
          expect(find.text('All'), findsOneWidget);
        },
      );

      testWidgets(
        'filtering composes with date grouping — a date with no matches '
        'drops its header entirely',
        (tester) async {
          UserAlertModel alertOn(String id, DateTime day, String riskLevel) =>
              UserAlertModel(
                id: id,
                title: 'Alert $id',
                body: 'Body $id',
                category: 'respiratory',
                city: 'Lahore',
                riskLevel: riskLevel,
                disease: 'Smog',
                recommendation: null,
                deepLink: '',
                riskEstimateId: 'r_$id',
                createdAt: day,
                read: true,
                readAt: null,
              );

          final repo = RecordingUserAlertsRepository([
            alertOn('newerHigh', DateTime(2020, 3, 15), 'High'),
            alertOn('olderLow', DateTime(2020, 3, 10), 'Low'),
          ]);
          addTearDown(repo.dispose);
          final container = ProviderContainer(
            overrides: [
              authStateProvider.overrideWith((ref) => Stream.value(_user())),
              userAlertsRepositoryProvider.overrideWithValue(repo),
            ],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(wrap(container));
          await tester.pumpAndSettle();

          expect(find.text('MAR 15, 2020'), findsOneWidget);
          expect(find.text('MAR 10, 2020'), findsOneWidget);

          await tester.tap(find.text('High'));
          await tester.pumpAndSettle();

          // The March 10 (Low) group is fully filtered out — its header
          // must not linger as an empty section.
          expect(find.text('MAR 15, 2020'), findsOneWidget);
          expect(find.text('MAR 10, 2020'), findsNothing);
        },
      );
    });

    group('entrance motion (S6A-07)', () {
      UserAlertModel alertWith({
        required String id,
        String riskLevel = 'High',
      }) => UserAlertModel(
        id: id,
        title: 'Alert $id',
        body: 'Body $id',
        category: 'respiratory',
        city: 'Lahore',
        riskLevel: riskLevel,
        disease: 'Smog',
        recommendation: null,
        deepLink: '',
        riskEstimateId: 'r_$id',
        createdAt: DateTime(2026, 6, 30),
        read: true,
        readAt: null,
      );

      testWidgets(
        'the first render wraps tiles in AppReveal, a filter change does '
        'not',
        (tester) async {
          final repo = RecordingUserAlertsRepository([
            alertWith(id: 'highAlert', riskLevel: 'High'),
            alertWith(id: 'lowAlert', riskLevel: 'Low'),
          ]);
          addTearDown(repo.dispose);
          final container = ProviderContainer(
            overrides: [
              authStateProvider.overrideWith((ref) => Stream.value(_user())),
              userAlertsRepositoryProvider.overrideWithValue(repo),
            ],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(wrap(container));
          // The inbox combines two streams. Check the entrance wrapper once
          // both initial snapshots have reached the screen.
          await tester.pumpAndSettle();

          expect(
            find.ancestor(
              of: find.text('Alert highAlert'),
              matching: find.byType(AppReveal),
            ),
            findsOneWidget,
          );

          await tester.tap(find.text('High'));
          await tester.pump();

          expect(find.text('Alert highAlert'), findsOneWidget);
          expect(
            find.ancestor(
              of: find.text('Alert highAlert'),
              matching: find.byType(AppReveal),
            ),
            findsNothing,
          );
        },
      );

      testWidgets(
        'a new alert streaming in after first load does not get re-wrapped '
        'in AppReveal',
        (tester) async {
          final repo = RecordingUserAlertsRepository([
            alertWith(id: 'existing'),
          ]);
          addTearDown(repo.dispose);
          final container = ProviderContainer(
            overrides: [
              authStateProvider.overrideWith((ref) => Stream.value(_user())),
              userAlertsRepositoryProvider.overrideWithValue(repo),
            ],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(wrap(container));
          await tester.pumpAndSettle(); // let the first entrance finish

          // A new alert streams in (e.g. a fresh push while the inbox is
          // open) — accessing the fake's private fields is legal here since
          // Dart privacy is per-file, not per-class.
          repo._alerts = [...repo._alerts, alertWith(id: 'brandNew')];
          repo._controller.add(repo._alerts);
          // pumpAndSettle (not a bare pump) so the broadcast stream event has
          // enough frames to propagate through the StreamProvider into a
          // rebuild — this only settles animation *progress*, it doesn't
          // remove AppReveal from the tree if it were ever mounted, so the
          // assertion below is unaffected either way.
          await tester.pumpAndSettle();

          expect(find.text('Alert brandNew'), findsOneWidget);
          expect(
            find.ancestor(
              of: find.text('Alert brandNew'),
              matching: find.byType(AppReveal),
            ),
            findsNothing,
          );
        },
      );
    });

    testWidgets(
      '"Mark all read" is disabled when there are no unread alerts '
      '(S6A-03)',
      (tester) async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', read: true),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        final button = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.done_all_rounded),
        );
        expect(button.onPressed, isNull);
      },
    );

    testWidgets(
      '"Mark all read" marks every alert read and confirms it (S6A-03)',
      (tester) async {
        final repo = RecordingUserAlertsRepository([
          _model(id: 'a1', read: false),
          _model(id: 'a2', read: false),
        ]);
        addTearDown(repo.dispose);
        final container = ProviderContainer(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(_user())),
            userAlertsRepositoryProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(wrap(container));
        await tester.pumpAndSettle();

        final enabledButton = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.done_all_rounded),
        );
        expect(enabledButton.onPressed, isNotNull);

        await tester.tap(find.widgetWithIcon(IconButton, Icons.done_all_rounded));
        await tester.pumpAndSettle();

        expect(repo.markedAllRead, 1);
        expect(find.text('All alerts marked as read'), findsOneWidget);
      },
    );
  });
}
