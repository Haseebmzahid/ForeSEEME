import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/repositories/api_admin_reads.dart';
import '../domain/constants/monitored_jobs.dart';
import '../domain/models/job_heartbeat.dart';
import '../domain/models/model_status.dart';
import '../domain/models/operational_metrics.dart';
import '../domain/repositories/system_status_repository.dart';
import 'admin_providers.dart';
import 'admin_read.dart';

final adminDashboardDataProvider = FutureProvider<Map<String, dynamic>>((ref) {
  ref.watch(isAdminProvider);
  return boundedAdminRead('dashboard', ref.watch(adminReadsProvider).dashboard);
}, retry: (_, _) => null);

final systemStatusRepositoryProvider = Provider<SystemStatusRepository>((ref) {
  return _ApiSystemStatus(() {
    if (ref.read(adminDashboardDataProvider).hasError) {
      ref.invalidate(adminDashboardDataProvider);
    }
    return ref.read(adminDashboardDataProvider.future);
  });
});

class _ApiSystemStatus implements SystemStatusRepository {
  _ApiSystemStatus(this.dashboard);
  final Future<Map<String, dynamic>> Function() dashboard;

  @override
  Future<List<JobHeartbeat>> getJobHeartbeats(List<String> jobIds) async {
    final data = await dashboard();
    final jobs = {
      for (final row
          in (data['heartbeats'] as List).cast<Map<String, dynamic>>())
        row['job'] as String: JobHeartbeat.fromJson(row),
    };
    return [for (final id in jobIds) jobs[id] ?? JobHeartbeat.none(id)];
  }

  @override
  Future<int?> getAlertVolume() async =>
      (await dashboard())['alertVolume'] as int?;

  @override
  Future<AccountMetrics?> getAccountMetrics() async {
    final row = (await dashboard())['accounts'] as Map<String, dynamic>?;
    if (row == null) return null;
    return AccountMetrics(
      totalUsers: row['totalUsers'] as int,
      activeUsers: row['activeUsers'] as int,
      windowDays: row['measurementWindowDays'] as int,
      generatedAt: DateTime.parse(row['generatedAt'] as String).toUtc(),
    );
  }

  Future<ModelStatus?> _model(String field) async {
    final row = (await dashboard())[field] as Map<String, dynamic>?;
    if (row == null) return null;
    return ModelStatus(
      version: row['version'] as String,
      generatedAt: DateTime.parse(row['generatedAt'] as String).toUtc(),
    );
  }

  @override
  Future<ModelStatus?> getDeployedModel() => _model('deployedModel');

  @override
  Future<ModelStatus?> getLatestModelStatus() => _model('latestModel');
}

final jobHeartbeatsProvider = FutureProvider.autoDispose<List<JobHeartbeat>>((
  ref,
) {
  final repository = ref.watch(systemStatusRepositoryProvider);
  ref.watch(isAdminProvider);
  return boundedAdminRead(
    'job heartbeats',
    () => repository.getJobHeartbeats(kMonitoredJobs),
  );
}, retry: (_, _) => null);

final alertVolumeProvider = FutureProvider.autoDispose<int?>((ref) {
  ref.watch(isAdminProvider);
  return boundedAdminRead(
    'alert volume',
    ref.watch(systemStatusRepositoryProvider).getAlertVolume,
  );
}, retry: (_, _) => null);

final latestModelStatusProvider = FutureProvider.autoDispose<ModelStatus?>((
  ref,
) {
  ref.watch(isAdminProvider);
  return boundedAdminRead(
    'latest estimate',
    ref.watch(systemStatusRepositoryProvider).getLatestModelStatus,
  );
}, retry: (_, _) => null);

final deployedModelProvider = FutureProvider.autoDispose<ModelStatus?>((ref) {
  ref.watch(isAdminProvider);
  return boundedAdminRead(
    'deployed model',
    ref.watch(systemStatusRepositoryProvider).getDeployedModel,
  );
}, retry: (_, _) => null);

final accountMetricsProvider = FutureProvider.autoDispose<AccountMetrics?>((
  ref,
) {
  ref.watch(isAdminProvider);
  return boundedAdminRead(
    'account metrics',
    ref.watch(systemStatusRepositoryProvider).getAccountMetrics,
  );
}, retry: (_, _) => null);
