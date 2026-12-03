import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/features/auth/data/repositories/firebase_auth_repository.dart';
import 'package:fyp_foreseeme/features/auth/data/repositories/session_api_client.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _User extends Fake implements User {
  @override
  String get uid => 'alice';

  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async =>
      'firebase-test-token';
}

class _FirebaseAuth extends Fake implements FirebaseAuth {
  _FirebaseAuth(this.events);
  final List<String> events;

  @override
  User? currentUser = _User();

  @override
  Future<void> signOut() async {
    events.add('firebase');
    currentUser = null;
  }
}

class _GoogleSignIn extends Fake implements GoogleSignIn {
  _GoogleSignIn(this.events);
  final List<String> events;

  @override
  Future<GoogleSignInAccount?> signOut() async {
    events.add('google');
    return null;
  }
}

void main() {
  for (final scenario in [
    (name: 'backend available', status: 204, attempts: 1),
    (name: 'backend unavailable', status: 502, attempts: 1),
    (name: 'tunnel stopped', status: 530, attempts: 1),
    (name: 'stale URL after tunnel restart', status: null, attempts: 2),
    (name: 'backend error', status: 500, attempts: 1),
  ]) {
    test('evaluation logout with ${scenario.name}', () async {
      final events = <String>[];
      final auth = _FirebaseAuth(events);
      final requests = <Uri>[];
      final service = SessionApiClient(
        MockClient((request) async {
          requests.add(request.url);
          final status = scenario.status;
          if (status == null) throw http.ClientException('old host gone');
          return http.Response('', status);
        }),
        'https://old-evaluation.trycloudflare.com',
      );
      final repository = FirebaseAuthRepository(
        firebaseAuth: auth,
        googleSignIn: _GoogleSignIn(events),
        revokeSessions: service.revoke,
      );
      final result = await repository.signOut();
      expect(auth.currentUser, isNull);
      expect(events, unorderedEquals(['firebase', 'google']));
      expect(
        requests,
        List.filled(
          scenario.attempts,
          Uri.parse(
            'https://old-evaluation.trycloudflare.com/v1/session/logout',
          ),
        ),
      );
      result.fold((error) {
        expect(scenario.status, isNot(204));
        expect(error.code, 'logout_unconfirmed');
      }, (_) => expect(scenario.status, 204));
    });
  }

  test(
    'evaluation logout waits for the retried server acknowledgement',
    () async {
      final events = <String>[];
      final auth = _FirebaseAuth(events);
      final retryStarted = Completer<void>();
      final acknowledgement = Completer<http.Response>();
      var requests = 0;
      final service = SessionApiClient(
        MockClient((_) async {
          if (++requests == 1) return http.Response('', 503);
          retryStarted.complete();
          return acknowledgement.future;
        }),
        'https://evaluation.trycloudflare.com',
      );
      final repository = FirebaseAuthRepository(
        firebaseAuth: auth,
        googleSignIn: _GoogleSignIn(events),
        revokeSessions: service.revoke,
      );
      final logout = repository.signOut();
      await retryStarted.future;
      expect(events, isEmpty);
      acknowledgement.complete(http.Response('', 204));
      final result = await logout;
      result.fold((error) => fail(error.message), (_) {});
      expect(auth.currentUser, isNull);
      expect(events, unorderedEquals(['firebase', 'google']));
      expect(requests, 2);
    },
  );

  test(
    'unregister failure does not prevent revocation or local sign-out',
    () async {
      final events = <String>[];
      final auth = _FirebaseAuth(events);
      final repository = FirebaseAuthRepository(
        firebaseAuth: auth,
        googleSignIn: _GoogleSignIn(events),
        unregisterNotifications: (uid, _) async {
          expect(uid, 'alice');
          events.add('unregister');
          throw StateError('offline');
        },
        revokeSessions: (_) async => events.add('revoke'),
      );
      final result = await repository.signOut();
      expect(events.take(2), ['unregister', 'revoke']);
      expect(events.skip(2), unorderedEquals(['firebase', 'google']));
      expect(auth.currentUser, isNull);
      result.fold(
        (error) => expect(error.code, 'logout_unconfirmed'),
        (_) => fail('Unconfirmed cleanup was reported as confirmed'),
      );
    },
  );

  for (final confirmed in [true, false]) {
    test(
      'local cleanup after global revocation confirmation=$confirmed',
      () async {
        final events = <String>[];
        final auth = _FirebaseAuth(events);
        final repository = FirebaseAuthRepository(
          firebaseAuth: auth,
          googleSignIn: _GoogleSignIn(events),
          revokeSessions: (token) async {
            expect(token, 'firebase-test-token');
            events.add('revoke');
            if (!confirmed) throw StateError('Network response unavailable');
          },
        );
        final result = await repository.signOut();
        expect(events.first, 'revoke');
        expect(events.skip(1), unorderedEquals(['firebase', 'google']));
        expect(auth.currentUser, isNull);
        result.fold((error) {
          expect(confirmed, isFalse);
          expect(error.code, 'logout_unconfirmed');
          expect(error.message, contains('could not be confirmed'));
        }, (_) => expect(confirmed, isTrue));
      },
    );
  }
}
