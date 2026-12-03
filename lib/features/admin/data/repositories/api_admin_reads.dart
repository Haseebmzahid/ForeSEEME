import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../auth/domain/models/user_directory_entry.dart';
import '../../../resources/domain/models/resource_article.dart';
import '../../../risk/domain/models/risk_override.dart';
import '../../domain/models/admin_activity_log_entry.dart';
import '../../domain/repositories/admin_activity_log_repository.dart';
import 'admin_api_client.dart';

final adminReadsProvider = Provider<ApiAdminReads>(
  (ref) => ApiAdminReads(ref.watch(adminApiClientProvider)),
);

class ApiAdminReads implements AdminActivityLogRepository {
  ApiAdminReads(this.api);

  final AdminApiClient api;

  Future<Map<String, dynamic>> dashboard() async =>
      (await api.get(['admin', 'dashboard']))!;

  Future<RiskOverride?> overrideFor(String city) async {
    final data = await api.get(['admin', 'overrides', city]);
    return data == null ? null : RiskOverride.fromJson(data);
  }

  Future<List<ResourceArticle>> articles() async => (await _pages('articles'))
      .map((data) => ResourceArticle.fromJson(data, id: data['id'] as String))
      .toList();

  Future<List<UserDirectoryEntry>> users() async =>
      (await _pages('users'))
          .map(
            (data) =>
                UserDirectoryEntry.fromJson(data, uid: data['id'] as String),
          )
          .toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  @override
  Future<List<AdminActivityLogEntry>> recent({int limit = 100}) async =>
      (await _pages('activity', limit: limit))
          .map(
            (data) =>
                AdminActivityLogEntry.fromJson(data, id: data['id'] as String),
          )
          .toList();

  Future<List<Map<String, dynamic>>> _pages(String area, {int? limit}) async {
    final items = <Map<String, dynamic>>[];
    String? cursor;
    do {
      final remaining = limit == null ? 100 : limit - items.length;
      if (remaining <= 0) break;
      final response = await api.get(
        ['admin', area],
        query: {'limit': remaining.clamp(1, 100).toString(), 'cursor': ?cursor},
      );
      items.addAll((response!['items'] as List).cast<Map<String, dynamic>>());
      cursor = response['next'] as String?;
    } while (cursor != null);
    return items;
  }
}
