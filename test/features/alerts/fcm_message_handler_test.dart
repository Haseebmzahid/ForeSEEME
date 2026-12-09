import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:fyp_foreseeme/features/alerts/domain/models/incoming_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/notification_permission_status.dart';
import 'package:fyp_foreseeme/features/alerts/domain/services/alert_presenter.dart';
import 'package:fyp_foreseeme/features/alerts/domain/services/push_messaging_service.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/services/fcm_message_handler.dart';

IncomingAlert _alert({
  String recipient = 'u1',
  String id = 'example-alert',
  String? type,
}) => IncomingAlert(
  data: {'recipientUid': recipient, 'alertId': id, 'notificationType': ?type},
  title: 'Private example title',
  body: 'Private example detail.',
  messageId: 'm1',
);

class FakeMessaging implements PushMessagingService {
  final _foreground = StreamController<IncomingAlert>.broadcast();
  final _opened = StreamController<IncomingAlert>.broadcast();
  IncomingAlert? initialMessage;

  void emitForeground(IncomingAlert a) => _foreground.add(a);
  void emitOpened(IncomingAlert a) => _opened.add(a);

  @override
  Stream<IncomingAlert> get onForegroundMessage => _foreground.stream;
  @override
  Stream<IncomingAlert> get onMessageOpened => _opened.stream;
  @override
  Future<IncomingAlert?> getInitialMessage() async => initialMessage;

  @override
  Future<NotificationPermissionStatus> permissionStatus() =>
      requestPermission();

  // Unused by these tests.
  @override
  Future<NotificationPermissionStatus> requestPermission() async =>
      NotificationPermissionStatus.granted;
  @override
  Future<String?> getToken() async => null;
  @override
  Stream<String> onTokenRefresh() => const Stream.empty();
}

class RecordingPresenter implements AlertPresenter {
  final shown = <IncomingAlert>[];

  @override
  Future<void> showForegroundAlert(IncomingAlert alert) async =>
      shown.add(alert);
}

void main() {
  late FakeMessaging messaging;
  late RecordingPresenter presenter;
  late List<String> navigated;
  late List<(String, String)> marked;
  late String? active;
  late FcmMessageHandler handler;

  FcmMessageHandler build({
    Future<({String id, String route})?> Function(String, String)? resolver,
    Future<bool> Function(IncomingAlert)? syncForegroundRisk,
  }) => FcmMessageHandler(
    messaging: messaging,
    presenter: presenter,
    navigate: navigated.add,
    currentUid: () => active,
    restoredUid: () async => active,
    resolveInboxRoute:
        resolver ??
        (uid, id) async =>
            (id: id, route: id == 'weekly' ? '/weekly-report' : '/resources'),
    markRead: (uid, id) async => marked.add((uid, id)),
    syncForegroundRisk: syncForegroundRisk,
  );

  setUp(() {
    messaging = FakeMessaging();
    presenter = RecordingPresenter();
    active = 'u1';
    navigated = [];
    marked = [];
  });
  tearDown(() => handler.dispose());

  test(
    'weekly foreground uses neutral copy without a Firestore lookup and taps still mark read',
    () async {
      handler = build(
        syncForegroundRisk: (_) async {
          fail('Typed weekly reports must bypass the risk sync lookup');
        },
      );
      await handler.start();
      messaging.emitForeground(
        _alert(id: 'weekly', type: IncomingAlert.weeklyReportType),
      );
      await pumpEventQueue();

      expect(presenter.shown.single.title, 'ForeSeeMe update');
      expect(
        presenter.shown.single.body,
        startsWith('Health awareness only — not a medical diagnosis.'),
      );
      expect(presenter.shown.single.body, isNot(contains('Private')));
      expect(navigated, isEmpty);
      expect(marked, isEmpty);
      await handler.openLocalPayload(
        '{"recipientUid":"u1","alertId":"weekly"}',
      );
      expect(navigated, ['/weekly-report']);
      expect(marked, [('u1', 'weekly')]);
    },
  );

  test(
    'untyped and unknown pushes without a confirmed weekly report stay silent',
    () async {
      handler = build();
      await handler.start();
      messaging.emitForeground(_alert());
      messaging.emitForeground(_alert(type: 'unknown'));
      await pumpEventQueue();
      expect(presenter.shown, isEmpty);
    },
  );

  test(
    'background and local taps resolve the authenticated inbox item',
    () async {
      handler = build();
      await handler.start();
      messaging.emitOpened(_alert());
      await pumpEventQueue();
      await handler.openLocalPayload(
        '{"recipientUid":"u1","alertId":"weekly"}',
      );

      expect(navigated, ['/resources', '/weekly-report']);
      expect(marked, [('u1', 'example-alert'), ('u1', 'weekly')]);
    },
  );

  test('local Firestore taps use the document ID and keep read sync', () async {
    handler = FcmMessageHandler(
      messaging: messaging,
      presenter: presenter,
      navigate: navigated.add,
      currentUid: () => active,
      restoredUid: () async => active,
      resolveInboxRoute: (_, _) async => throw StateError('Old push resolver'),
      resolveLocalInboxRoute: (uid, id) async {
        expect((uid, id), ('u1', 'doc-id'));
        return (id: id, route: '/resources');
      },
      markRead: (uid, id) async => marked.add((uid, id)),
    );
    await handler.openLocalPayload(
      '{"recipientUid":"u1","alertId":"doc-id","firestoreItem":"1"}',
      restoring: true,
    );
    expect(navigated, ['/resources']);
    expect(marked, [('u1', 'doc-id')]);
  });

  test(
    'terminated launch uses the restored UID and server-backed route',
    () async {
      messaging.initialMessage = _alert(id: 'weekly');
      handler = build();
      await handler.start();
      expect(navigated, ['/weekly-report']);
    },
  );

  test('foreign pushes and taps are ignored in every delivery path', () async {
    final foreign = _alert(recipient: 'previous-user');
    messaging.initialMessage = foreign;
    handler = build();
    await handler.start();
    messaging.emitForeground(foreign);
    messaging.emitOpened(foreign);
    await handler.openLocalPayload(
      '{"recipientUid":"previous-user","alertId":"weekly"}',
    );
    await pumpEventQueue();

    expect(presenter.shown, isEmpty);
    expect(navigated, isEmpty);
    expect(marked, isEmpty);
  });

  test(
    'sign-out during the inbox read prevents navigation and read marking',
    () async {
      final pending = Completer<({String id, String route})?>();
      handler = build(resolver: (_, _) => pending.future);
      await handler.start();
      messaging.emitOpened(_alert());
      await pumpEventQueue();
      active = 'u2';
      pending.complete((id: 'example-alert', route: '/weekly-report'));
      await pumpEventQueue();

      expect(navigated, isEmpty);
      expect(marked, isEmpty);
    },
  );

  test(
    'a missing inbox document opens the owner inbox without a read write',
    () async {
      handler = build(resolver: (_, _) async => null);
      await handler.start();
      messaging.emitOpened(_alert());
      await pumpEventQueue();

      expect(navigated, ['/alerts']);
      expect(marked, isEmpty);
    },
  );

  test('a document reference containing a path is rejected', () async {
    handler = build();
    await handler.start();
    messaging.emitOpened(_alert(id: 'other/path'));
    await pumpEventQueue();
    expect(navigated, isEmpty);
  });
}
