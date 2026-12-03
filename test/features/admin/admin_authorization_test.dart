import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/features/admin/data/admin_passkey_session.dart';
import 'package:fyp_foreseeme/features/admin/data/repositories/admin_api_client.dart';
import 'package:fyp_foreseeme/features/admin/data/repositories/firebase_admin_repository.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_providers.dart';

class _App extends Fake implements FirebaseApp {
  @override
  FirebaseOptions get options => const FirebaseOptions(
    apiKey: 'test-key',
    appId: 'test-app',
    messagingSenderId: 'test-sender',
    projectId: 'foreseeme-test',
  );
}

class _Auth extends Fake implements FirebaseAuth {
  final events = StreamController<User?>.broadcast();

  @override
  final FirebaseApp app = _App();

  @override
  User? currentUser;

  void update(User? user) {
    currentUser = user;
    events.add(user);
  }

  @override
  Stream<User?> idTokenChanges() async* {
    yield currentUser;
    yield* events.stream;
  }
}

class _User extends Fake implements User {
  _User([this.claim]);

  Object? claim;

  @override
  String get uid => 'operator-test-uid';

  @override
  String? get email => 'admin@example.com';

  @override
  Future<IdTokenResult> getIdTokenResult([bool forceRefresh = false]) async =>
      _Token(claim);
}

class _Token extends Fake implements IdTokenResult {
  _Token(this.claim);

  final Object? claim;

  @override
  Map<String, dynamic> get claims => {if (claim != null) 'admin': claim};
}

class _Api extends Fake implements AdminApiClient {
  var checks = 0;
  Map<String, dynamic> status = {'enrolled': false, 'expiresAt': null};
  Object? error;
  Future<Map<String, dynamic>>? pendingStatus;

  @override
  Future<String> bind(User user) =>
      AdminPasskeySession.instance.bind(user.uid, () async => 'test-handle');

  @override
  Future<Map<String, dynamic>> request(
    List<String> path, {
    Map<String, dynamic>? payload,
  }) async {
    expect(path, ['passkeys', 'status']);
    checks++;
    if (error case final failure?) throw failure;
    if (pendingStatus case final pending?) return pending;
    return status;
  }
}

void main() {
  late _Auth auth;
  late _Api api;
  late FirebaseAdminRepository repository;
  late ProviderContainer container;
  ProviderSubscription<AsyncValue<AdminSessionStatus>>? subscription;

  setUp(() async {
    await AdminPasskeySession.instance.clear();
    auth = _Auth();
    api = _Api();
    repository = FirebaseAdminRepository(auth: auth, api: api);
    container = ProviderContainer(
      overrides: [adminRepositoryProvider.overrideWithValue(repository)],
    );
    subscription = null;
  });

  tearDown(() async {
    container.dispose();
    await auth.events.close();
    await AdminPasskeySession.instance.clear();
  });

  Future<AdminSessionStatus> read() {
    subscription ??= container.listen(adminAuthorizationProvider, (_, _) {});
    return container.read(adminAuthorizationProvider.future);
  }

  test('signed out has its own state and skips the admin backend', () async {
    expect(await read(), AdminSessionStatus.notSignedIn);
    expect(await container.read(isAdminProvider.future), isFalse);
    expect(api.checks, 0);
  });

  for (final claim in [null, false, 'true']) {
    test('admin-like email with claim $claim is a non-admin', () async {
      auth.currentUser = _User(claim);
      expect(await read(), AdminSessionStatus.nonAdmin);
      expect(await container.read(isAdminProvider.future), isFalse);
      expect(api.checks, 0);
    });
  }

  test('verified claim and no enrolled passkey requires MFA setup', () async {
    auth.currentUser = _User(true);
    expect(await read(), AdminSessionStatus.needsEnrollment);
    await expectLater(container.read(isAdminProvider.future), throwsException);
  });

  test('an enrolled passkey still requires backend verification', () async {
    auth.currentUser = _User(true);
    api.status = {'enrolled': true, 'expiresAt': null};
    expect(await read(), AdminSessionStatus.needsVerification);
    await expectLater(container.read(isAdminProvider.future), throwsException);
  });

  test('backend confirmed second factor enables the admin UI', () async {
    auth.currentUser = _User(true);
    api.status = {
      'enrolled': true,
      'expiresAt': DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    };
    expect(await read(), AdminSessionStatus.elevated);
    expect(await container.read(isAdminProvider.future), isTrue);
  });

  test('an expired backend confirmation leaves admin access locked', () async {
    auth.currentUser = _User(true);
    api.status = {'enrolled': true, 'expiresAt': 1};
    expect(await read(), AdminSessionStatus.expired);
    await expectLater(container.read(isAdminProvider.future), throwsException);
  });

  test('an inconsistent backend response cannot enable the admin UI', () async {
    auth.currentUser = _User(true);
    api.status = {
      'enrolled': false,
      'expiresAt': DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    };
    expect(await read(), AdminSessionStatus.unavailable);
    await expectLater(container.read(isAdminProvider.future), throwsException);
  });

  test('a backend denial takes precedence over the local claim', () async {
    auth.currentUser = _User(true);
    api.error = const AdminApiException('admin_required');
    expect(await read(), AdminSessionStatus.roleVerificationFailed);
    await expectLater(container.read(isAdminProvider.future), throwsException);
  });

  test('temporary failure is distinct and can recover on retry', () async {
    auth.currentUser = _User(true);
    api.error = const AdminApiException('passkeys_unavailable');
    expect(await read(), AdminSessionStatus.unavailable);
    await expectLater(container.read(isAdminProvider.future), throwsException);

    api.error = null;
    container.invalidate(adminAuthorizationProvider);
    expect(await read(), AdminSessionStatus.needsEnrollment);
  });

  test('API timeout is distinct from temporary unavailability', () async {
    auth.currentUser = _User(true);
    api.error = const AdminApiException('timeout');
    expect(await read(), AdminSessionStatus.timedOut);
    await expectLater(
      container.read(isAdminProvider.future),
      throwsA(isA<TimeoutException>()),
    );
  });

  test(
    'an unreachable service fails closed and retry checks the passkey state',
    () async {
      auth.currentUser = _User(true);
      api.error = const AdminApiException('backend_unreachable');
      expect(await read(), AdminSessionStatus.serviceUnreachable);
      await expectLater(
        container.read(isAdminProvider.future),
        throwsException,
      );

      api.error = null;
      api.status = {'enrolled': true, 'expiresAt': null};
      container.invalidate(adminAuthorizationProvider);
      expect(await read(), AdminSessionStatus.needsVerification);
      await expectLater(
        container.read(isAdminProvider.future),
        throwsException,
      );
    },
  );

  test('a late response after the deadline cannot confirm elevation', () async {
    auth.currentUser = _User(true);
    final response = Completer<Map<String, dynamic>>();
    api.pendingStatus = response.future;
    await expectLater(
      repository.sessionStatus(timeout: const Duration(milliseconds: 50)),
      throwsA(isA<TimeoutException>()),
    );
    expect(api.checks, 1);
    response.complete({
      'enrolled': true,
      'expiresAt': DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    });
    await Future<void>.delayed(Duration.zero);
    expect(
      AdminPasskeySession.instance.hasElevationFor(auth.currentUser!.uid),
      isFalse,
    );
  });

  test('rechecks on sign-in, same-user token refresh and sign-out', () async {
    expect(await read(), AdminSessionStatus.notSignedIn);
    final user = _User();
    auth.update(user);
    await container.pump();
    expect(await read(), AdminSessionStatus.nonAdmin);

    user.claim = true;
    api.status = {
      'enrolled': true,
      'expiresAt': DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    };
    auth.update(user);
    await container.pump();
    expect(await read(), AdminSessionStatus.elevated);
    expect(await container.read(isAdminProvider.future), isTrue);

    user.claim = false;
    auth.update(user);
    await container.pump();
    expect(await read(), AdminSessionStatus.nonAdmin);
    expect(await container.read(isAdminProvider.future), isFalse);

    auth.update(null);
    await container.pump();
    expect(await read(), AdminSessionStatus.notSignedIn);
  });
}
