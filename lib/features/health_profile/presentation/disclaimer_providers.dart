import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/domain/models/user_model.dart';
import '../../auth/presentation/auth_providers.dart';
import '../domain/repositories/disclaimer_repository.dart';
import 'health_profile_providers.dart';

Future<T> _operation<T>(
  String operation,
  UserModel user,
  Future<T> Function() run,
) async {
  final context =
      'Disclaimer operation=$operation path=medicalDisclaimerAcceptances/${user.uid}/versions/$currentDisclaimerVersion '
      'authenticated=true verified=${user.emailVerified} version=$currentDisclaimerVersion';
  if (kDebugMode) debugPrint(context);
  try {
    return await run().timeout(disclaimerTimeout);
  } catch (error) {
    if (kDebugMode) {
      debugPrint(
        '$context type=${error.runtimeType} '
        'code=${error is FirebaseException
            ? error.code
            : error is InvalidAcceptance
            ? error.reason
            : "unknown"}',
      );
    }
    rethrow;
  }
}

final disclaimerAcceptedProvider = FutureProvider<bool>((ref) async {
  final user = await ref.watch(authStateProvider.future);
  if (user == null || !user.emailVerified) return false;
  final repository = ref.watch(disclaimerRepositoryProvider);
  return _operation(
    'read',
    user,
    () => repository.hasAccepted(user.uid, currentDisclaimerVersion),
  );
}, retry: (_, _) => null);

final acceptDisclaimerProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    final user = ref.read(authStateProvider).value;
    if (user == null || !user.emailVerified) {
      throw const DisclaimerSessionExpired();
    }
    await _operation(
      'write',
      user,
      () => ref
          .read(disclaimerRepositoryProvider)
          .accept(user.uid, currentDisclaimerVersion),
    );
    final current = ref.read(authStateProvider).value;
    if (current?.uid != user.uid || current?.emailVerified != true) {
      throw const DisclaimerSessionExpired();
    }
    // Router listens to this provider. Only its confirmed server read unlocks home.
    ref.invalidate(disclaimerAcceptedProvider);
  };
});
