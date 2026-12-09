import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:fyp_foreseeme/core/network/admin_transport.dart';
import 'package:fyp_foreseeme/core/network/https_api_url.dart';
import '../admin_passkey_session.dart';

final adminApiClientProvider = Provider<AdminApiClient>((ref) {
  final client = createAdminTransport();
  ref.onDispose(client.close);
  return AdminApiClient(client);
});

class AdminApiException implements Exception {
  final String code;
  final String? requestId;

  const AdminApiException(this.code, {this.requestId});

  @override
  String toString() {
    final message = switch (code) {
      'not_configured' => 'The administrative service is not configured.',
      'admin_session_required' ||
      'recent_sign_in_required' ||
      'invalid_session' ||
      'mfa_required' => 'Verify your administrator passkey again.',
      'recent_primary_required' =>
        'Sign out and sign in again, then return to verify your passkey.',
      'verified_email_required' =>
        'Verify your email before setting up administrator access.',
      'passkeys_unavailable' =>
        'The administrator passkey service is unavailable. Try again shortly.',
      'passkey_enrollment_code_required' =>
        'Enter a valid enrollment code from your service operator.',
      'passkey_verification_required' =>
        'Verify an existing passkey before adding another.',
      'passkey_challenge_invalid' || 'passkey_challenge_expired' =>
        'The passkey request ended. Try again to start a new request.',
      'passkey_verification_failed' =>
        'The passkey could not be verified. Try again or use your backup.',
      'passkey_enrollment_required' =>
        'Set up your first administrator passkey.',
      'last_passkey' =>
        'Add and verify a backup before removing your last passkey.',
      'passkey_limit' => 'This account has reached its passkey limit.',
      'admin_required' => 'An administrator session is required.',
      'account_operation_pending' =>
        'This account has a pending operation. Contact the service operator.',
      'protected_account' => 'This administrator account is protected.',
      'invitation_unavailable' => 'Invitation email is not configured.',
      'invitation_pending' =>
        'An invitation is already in progress for this email.',
      'invitation_delivery_unconfirmed' =>
        'The account was created. Email could not be confirmed. Submit the same address to retry delivery.',
      'invitation_restart_required' =>
        'The original account no longer exists. Submit again to start a new invitation.',
      'account_exists' => 'An account already exists for this email.',
      'article_exists' =>
        'An article already uses this link. Choose a different title.',
      'article_missing' =>
        'This article no longer exists. Refresh the article list.',
      'no_active_override' => 'There is no active override to clear.',
      'rate_limited' => 'Too many changes. Wait a minute and try again.',
      'invalid_input' ||
      'invalid_expiry' => 'Review the fields and submit again.',
      'unavailable' =>
        'The administrative service could not be reached. Check your connection and try again.',
      'backend_unreachable' =>
        'The administrator service is unreachable. Retry when the service is online.',
      'operation_unconfirmed' || 'timeout' =>
        'The outcome could not be confirmed. Refresh before retrying.',
      _ => 'The administrative action could not be completed.',
    };
    return requestId == null ? message : '$message Reference $requestId.';
  }
}

// Send admin requests with the session information expected by the backend. The backend owns authorization and the audit trail.
class AdminApiClient {
  final http.Client _client;
  AdminApiClient(this._client);

  Future<void> post(List<String> path, [Map<String, dynamic>? payload]) async {
    await request(path, payload: payload);
  }

  Future<String> bind(User user) async {
    final session = AdminPasskeySession.instance;
    return session.bind(user.uid, () async {
      final result = await _send(user, ['admin', 'session', 'bind']);
      final handle = result['handle'];
      if (handle is! String ||
          !RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(handle)) {
        throw const AdminApiException('unavailable');
      }
      return handle;
    });
  }

  Future<Map<String, dynamic>> request(
    List<String> path, {
    Map<String, dynamic>? payload,
  }) async {
    final data = await _authorized(path, payload: payload);
    return data as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>?> get(
    List<String> path, {
    Map<String, String>? query,
  }) async {
    final data = await _authorized(path, read: true, query: query);
    return data as Map<String, dynamic>?;
  }

  Future<Object?> _authorized(
    List<String> path, {
    Map<String, dynamic>? payload,
    bool read = false,
    Map<String, String>? query,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) throw const AdminApiException('invalid_session');
    final session = AdminPasskeySession.instance;
    final generation = session.generation;
    final handle = session.handleFor(user.uid);
    if (handle == null) throw const AdminApiException('admin_session_required');
    try {
      final result = await _send(
        user,
        path,
        handle: handle,
        payload: payload,
        read: read,
        query: query,
      );
      if (generation != session.generation) {
        throw const AdminApiException('invalid_session');
      }
      return result;
    } on AdminApiException catch (error) {
      if (generation == session.generation &&
          const {
            'admin_session_required',
            'invalid_session',
            'admin_required',
            'primary_session_required',
            'verified_email_required',
          }.contains(error.code)) {
        await session.clear();
      }
      if (generation == session.generation &&
          error.code == 'passkey_verification_required' &&
          (read || path.first != 'passkeys')) {
        session.confirm(user.uid, generation, null);
      }
      rethrow;
    }
  }

  Future<dynamic> _send(
    User user,
    List<String> path, {
    String? handle,
    Map<String, dynamic>? payload,
    bool read = false,
    Map<String, String>? query,
  }) async {
    const configured = String.fromEnvironment('ADMIN_API_URL');
    final base = httpsApiUrl(configured);
    if (base == null) throw const AdminApiException('not_configured');
    try {
      final generation = AdminPasskeySession.instance.generation;
      final token = await user.getIdToken().timeout(const Duration(seconds: 8));
      if (token == null ||
          FirebaseAuth.instance.currentUser?.uid != user.uid ||
          generation != AdminPasskeySession.instance.generation) {
        throw const AdminApiException('invalid_session');
      }
      final endpoint = base.replace(
        pathSegments: [
          ...base.pathSegments.where((segment) => segment.isNotEmpty),
          'v1',
          ...path,
        ],
        queryParameters: query,
      );
      final request = http.Request(read ? 'GET' : 'POST', endpoint)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $token';
      if (handle != null) request.headers['X-ForeSeeMe-Admin-Session'] = handle;
      if (payload != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(payload);
      }
      final response = await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(Duration(seconds: read ? 15 : 25));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return response.body.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(response.body);
      }
      // A tunnel or gateway can fail before the request reaches ForeSeeMe.
      if (const {
        502,
        504,
        521,
        522,
        523,
        524,
        529,
        530,
      }.contains(response.statusCode)) {
        throw const AdminApiException('backend_unreachable');
      }
      final decoded = jsonDecode(response.body);
      final detail = decoded is Map ? decoded['detail'] : null;
      final code = detail is Map ? detail['code'] : null;
      final requestId = detail is Map ? detail['requestId'] : null;
      throw AdminApiException(
        code is String ? code : 'unavailable',
        requestId:
            requestId is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId)
            ? requestId
            : null,
      );
    } on TimeoutException {
      throw const AdminApiException('timeout');
    } on http.ClientException {
      throw const AdminApiException('backend_unreachable');
    } on FirebaseAuthException catch (error) {
      if (const {
        'user-disabled',
        'user-not-found',
        'user-token-expired',
        'invalid-user-token',
      }.contains(error.code)) {
        throw const AdminApiException('invalid_session');
      }
      throw const AdminApiException('unavailable');
    } on AdminApiException {
      rethrow;
    } catch (_) {
      throw const AdminApiException('unavailable');
    }
  }
}
