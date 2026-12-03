import 'dart:async';
import 'dart:developer' as developer;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../../domain/repositories/admin_repository.dart';
import '../admin_passkey_session.dart';
import 'admin_api_client.dart';

enum AdminSessionStatus {
  notSignedIn,
  nonAdmin,
  needsEnrollment,
  needsVerification,
  elevated,
  expired,
  revoked,
  roleVerificationFailed,
  serviceUnreachable,
  unavailable,
  timedOut;

  bool requireAdmin() => switch (this) {
    notSignedIn || nonAdmin => false,
    elevated => true,
    needsEnrollment ||
    needsVerification => throw FirebaseAuthException(code: 'passkey-required'),
    expired => throw FirebaseAuthException(code: 'passkey-expired'),
    revoked => throw FirebaseAuthException(code: 'admin-session-revoked'),
    roleVerificationFailed => throw FirebaseAuthException(
      code: 'admin-role-verification-failed',
    ),
    serviceUnreachable => throw const AdminApiException('backend_unreachable'),
    unavailable => throw FirebaseAuthException(code: 'unavailable'),
    timedOut => throw TimeoutException('Administrator authorization timed out'),
  };
}

class FirebaseAdminRepository implements AdminRepository {
  final FirebaseAuth _auth;
  final AdminApiClient? _api;

  FirebaseAdminRepository({FirebaseAuth? auth, AdminApiClient? api})
    : _auth = auth ?? FirebaseAuth.instance,
      _api = api;

  Stream<User?> idTokenChanges() => _auth.idTokenChanges();

  Future<AdminSessionStatus> sessionStatus({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final user = _auth.currentUser;
    bool? adminClaimPresent;
    String? errorCode;
    var timedOut = false;

    void checkCurrent(int generation) {
      if (timedOut ||
          _auth.currentUser?.uid != user?.uid ||
          generation != AdminPasskeySession.instance.generation) {
        throw const AdminApiException('invalid_session');
      }
    }

    Future<AdminSessionStatus> read() async {
      final session = AdminPasskeySession.instance;
      session.observe(user?.uid);
      if (user == null) return AdminSessionStatus.notSignedIn;
      var generation = session.generation;
      final primary = await user.getIdTokenResult();
      adminClaimPresent = primary.claims?.containsKey('admin') ?? false;
      checkCurrent(generation);
      if (primary.claims?['admin'] != true) {
        if (session.handleFor(user.uid) != null) await session.clear();
        return AdminSessionStatus.nonAdmin;
      }
      final api = _api;
      if (api == null) throw const AdminApiException('not_configured');
      Map<String, dynamic> status;
      try {
        await api.bind(user);
        checkCurrent(generation);
        status = await api.request(['passkeys', 'status']);
      } on AdminApiException catch (error) {
        if (error.code != 'admin_session_required' ||
            timedOut ||
            _auth.currentUser?.uid != user.uid) {
          rethrow;
        }
        // The API client can clear an invalid binding before this retry.
        final binding = api.bind(user);
        generation = session.generation;
        await binding;
        checkCurrent(generation);
        status = await api.request(['passkeys', 'status']);
      }
      checkCurrent(generation);
      final enrolled = status['enrolled'];
      final expiry = status['expiresAt'] as int?;
      if (enrolled is! bool ||
          !status.containsKey('expiresAt') ||
          (!enrolled && expiry != null)) {
        throw const AdminApiException('invalid_status');
      }
      final previouslyExpired = session.expiredFor(user.uid);
      session.confirm(user.uid, generation, expiry);
      if (expiry != null && expiry > DateTime.now().millisecondsSinceEpoch) {
        return AdminSessionStatus.elevated;
      }
      if (!enrolled) return AdminSessionStatus.needsEnrollment;
      return previouslyExpired || expiry != null
          ? AdminSessionStatus.expired
          : AdminSessionStatus.needsVerification;
    }

    try {
      return await read().timeout(
        timeout,
        onTimeout: () {
          timedOut = true;
          throw TimeoutException(
            'Administrator authorization timed out',
            timeout,
          );
        },
      );
    } on FirebaseAuthException catch (error) {
      errorCode = error.code;
      if (const {
        'user-disabled',
        'user-not-found',
        'user-token-expired',
        'invalid-user-token',
      }.contains(error.code)) {
        if (user != null &&
            AdminPasskeySession.instance.handleFor(user.uid) != null) {
          await AdminPasskeySession.instance.clear();
        }
        return AdminSessionStatus.revoked;
      }
      rethrow;
    } on AdminApiException catch (error) {
      errorCode = error.code;
      if (error.code == 'backend_unreachable') {
        return AdminSessionStatus.serviceUnreachable;
      }
      if (error.code == 'admin_required') {
        return AdminSessionStatus.roleVerificationFailed;
      }
      if (error.code == 'invalid_session') {
        return AdminSessionStatus.revoked;
      }
      rethrow;
    } on FirebaseException catch (error) {
      errorCode = error.code;
      rethrow;
    } on TimeoutException {
      errorCode = 'timeout';
      rethrow;
    } catch (error) {
      errorCode = error.runtimeType.toString();
      rethrow;
    } finally {
      if (kDebugMode) {
        developer.log(
          'projectId=${_auth.app.options.projectId} uid=${user?.uid ?? "none"} '
          'adminClaimPresent=${adminClaimPresent ?? "unknown"} '
          'code=${errorCode ?? "none"}',
          name: 'foreseeme.admin.authorization',
        );
      }
    }
  }

  @override
  Future<bool> isCurrentUserAdmin() async =>
      (await sessionStatus()).requireAdmin();
}
