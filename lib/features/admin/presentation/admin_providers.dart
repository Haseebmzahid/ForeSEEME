import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/admin_passkey_session.dart';
import 'package:fyp_foreseeme/features/admin/data/repositories/admin_api_client.dart';
import 'package:fyp_foreseeme/features/admin/data/repositories/firebase_admin_repository.dart';
import 'package:fyp_foreseeme/features/admin/presentation/activity_log_providers.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_read.dart';
import 'package:fyp_foreseeme/features/risk/domain/models/risk_estimate_model.dart';
import 'package:fyp_foreseeme/features/risk/domain/models/risk_override.dart';
import '../data/repositories/api_admin_reads.dart';
import 'package:fyp_foreseeme/features/risk/presentation/risk_override_provider.dart';

final adminRepositoryProvider = Provider<FirebaseAdminRepository>((ref) {
  return FirebaseAdminRepository(api: ref.watch(adminApiClientProvider));
});

final _adminTokenChangesProvider = StreamProvider.autoDispose((ref) {
  return ref.watch(adminRepositoryProvider).idTokenChanges();
}, retry: (_, _) => null);

final adminAuthorizationProvider =
    FutureProvider.autoDispose<AdminSessionStatus>((ref) async {
      try {
        final repository = ref.watch(adminRepositoryProvider);
        // The profile user stream filters out changes that only affect claims.
        await ref
            .watch(_adminTokenChangesProvider.future)
            .timeout(adminReadTimeout);
        if (!ref.mounted) return AdminSessionStatus.unavailable;
        final changes = AdminPasskeySession.instance.changes;
        changes.addListener(ref.invalidateSelf);
        ref.onDispose(() => changes.removeListener(ref.invalidateSelf));
        return await repository.sessionStatus();
      } catch (error) {
        return isAdminReadTimeout(error)
            ? AdminSessionStatus.timedOut
            : AdminSessionStatus.unavailable;
      }
    }, retry: (_, _) => null);

final isAdminProvider = FutureProvider<bool>((ref) async {
  final status = await ref.watch(adminAuthorizationProvider.future);
  return status.requireAdmin();
}, retry: (_, _) => null);

void retryAdminAuthorization(WidgetRef ref) {
  ref.invalidate(_adminTokenChangesProvider);
  ref.invalidate(adminAuthorizationProvider);
}

final adminOverrideForCityProvider = FutureProvider.autoDispose
    .family<RiskOverride?, String>((ref, city) async {
      ref.watch(isAdminProvider);
      final repository = ref.watch(adminReadsProvider);
      final override = await boundedAdminRead(
        'city override',
        () => repository.overrideFor(city),
      );
      if (!ref.mounted || override == null || !override.isActive()) return null;
      if (override.expiresAt case final expiration?) {
        final timer = Timer(
          expiration.difference(DateTime.now()),
          ref.invalidateSelf,
        );
        ref.onDispose(timer.cancel);
      }
      return override;
    }, retry: (_, _) => null);

class AdminOverrideController extends AsyncNotifier<void> {
  @override
  Future<void> build() async {}

  Future<void> submit({
    required String city,
    required RiskLevel riskLevel,
    required String disease,
    required String reason,
    DateTime? expiresAt,
    DateTime? now,
  }) => _change(
    city,
    ['overrides', city],
    {
      'riskLevel': riskLevel.toJson(),
      'disease': disease,
      'reason': reason.trim(),
      'expiresAt':
          (expiresAt ?? (now ?? DateTime.now()).add(const Duration(hours: 24)))
              .toUtc()
              .toIso8601String(),
    },
  );

  Future<void> clear(String city) =>
      _change(city, ['overrides', city, 'clear']);

  Future<void> _change(
    String city,
    List<String> path, [
    Map<String, dynamic>? payload,
  ]) async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() async {
      await ref.read(adminApiClientProvider).post(path, payload);
      ref.invalidate(activeOverrideForCityProvider(city));
      ref.invalidate(adminOverrideForCityProvider(city));
      ref.invalidate(currentCityOverrideProvider);
      ref.invalidate(recentActivityLogProvider);
    });
  }
}

final adminOverrideControllerProvider =
    AsyncNotifierProvider<AdminOverrideController, void>(
      AdminOverrideController.new,
    );
