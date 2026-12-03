import 'dart:async';
import 'dart:developer' as developer;

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../data/repositories/admin_api_client.dart';

const adminReadTimeout = Duration(seconds: 12);

String? _adminErrorCode(Object error) => switch (error) {
  FirebaseException(:final code) || AdminApiException(:final code) => code,
  _ => null,
};

bool isAdminReadTimeout(Object error) =>
    error is TimeoutException ||
    const {'timeout', 'deadline-exceeded'}.contains(_adminErrorCode(error));

Future<T> boundedAdminRead<T>(
  String operation,
  Future<T> Function() read, {
  Duration timeout = adminReadTimeout,
}) async {
  try {
    return await read().timeout(timeout);
  } catch (error) {
    if (kDebugMode) {
      final code =
          _adminErrorCode(error) ??
          (isAdminReadTimeout(error)
              ? 'timeout'
              : error.runtimeType.toString());
      developer.log('$operation failed ($code)', name: 'foreseeme.admin');
    }
    rethrow;
  }
}

class AdminReadError extends StatelessWidget {
  final String message;
  final Object error;
  final VoidCallback retry;

  const AdminReadError({
    super.key,
    required this.message,
    required this.error,
    required this.retry,
  });

  @override
  Widget build(BuildContext context) {
    final code = _adminErrorCode(error);
    final reason = switch (code) {
      'passkey-required' ||
      'passkey-expired' => 'Verify your administrator passkey.',
      'admin-session-revoked' =>
        'This administrator session was revoked. Sign in again or contact the service operator.',
      'admin-role-verification-failed' || 'admin_required' =>
        'The service could not confirm your administrator role. Contact the service operator if this persists.',
      'backend_unreachable' =>
        'The administrator service is unreachable. Retry when the service is online.',
      'permission-denied' || 'unauthenticated' =>
        'Check your administrator session and sign in again if needed.',
      'unavailable' ||
      'network-request-failed' => 'Check your connection and try again.',
      'failed-precondition' => 'Check the Firestore configuration and indexes.',
      _ when isAdminReadTimeout(error) => 'The request timed out. Try again.',
      _ => 'Try again. If the problem persists, contact the service operator.',
    };
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$message $reason', textAlign: TextAlign.center),
          TextButton(onPressed: retry, child: const Text('Retry')),
        ],
      ),
    );
  }
}
