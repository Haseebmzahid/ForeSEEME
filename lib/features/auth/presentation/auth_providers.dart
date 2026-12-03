import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fyp_foreseeme/core/network/admin_transport.dart';
import '../data/repositories/session_api_client.dart';
import '../../alerts/presentation/alerts_providers.dart';
import '../../admin/data/admin_passkey_session.dart';
import '../../admin/data/repositories/admin_api_client.dart';
import 'package:fyp_foreseeme/features/auth/domain/repositories/auth_repository.dart';
import 'package:fyp_foreseeme/features/auth/domain/repositories/user_directory_repository.dart';
import 'package:fyp_foreseeme/features/auth/data/repositories/firebase_auth_repository.dart';
import 'package:fyp_foreseeme/features/auth/data/repositories/firestore_user_directory_repository.dart';
import 'package:fyp_foreseeme/features/auth/domain/models/user_model.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_notifier.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_state.dart';

final sessionApiClientProvider = Provider<SessionApiClient>((ref) {
  final client = createAdminTransport();
  ref.onDispose(client.close);
  return SessionApiClient(
    client,
    const String.fromEnvironment('ADMIN_API_URL'),
  );
});

final authRepositoryProvider = Provider<AuthRepository>((ref) {
  final sessions = ref.watch(sessionApiClientProvider);
  final admin = ref.watch(adminApiClientProvider);
  return FirebaseAuthRepository(
    revokeSessions: sessions.revoke,
    prepareAdminSession: (user) async {
      final session = AdminPasskeySession.instance;
      final generation = session.generation;
      final token = await user.getIdTokenResult();
      if (session.generation == generation &&
          token.claims?['admin'] == true &&
          token.claims?['email_verified'] == true) {
        await admin.bind(user);
      }
    },
    unregisterNotifications: (uid, bearer) =>
        ref.read(alertsControllerProvider.notifier).unregister(uid, bearer),
  );
});

/// The admin user directory (Sprint M8.4). Written by [AuthNotifier] /
/// `HealthProfileNotifier` as a best-effort side effect, read by the admin
/// surface.
final userDirectoryRepositoryProvider = Provider<UserDirectoryRepository>((
  ref,
) {
  return const FirestoreUserDirectoryRepository();
});

final authStateProvider = StreamProvider<UserModel?>((ref) {
  final repository = ref.watch(authRepositoryProvider);
  return repository.currentUser;
});

final authNotifierProvider = NotifierProvider<AuthNotifier, AuthState>(() {
  return AuthNotifier();
});
