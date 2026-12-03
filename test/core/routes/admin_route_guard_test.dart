import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/core/routes/app_router.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_providers.dart';
import 'package:fyp_foreseeme/features/admin/presentation/widgets/admin_bottom_nav_bar.dart';
import 'package:fyp_foreseeme/features/admin/presentation/widgets/not_authorized_view.dart';
import 'package:fyp_foreseeme/features/auth/domain/models/user_model.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_providers.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/disclaimer_providers.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/health_profile_providers.dart';

void main() {
  testWidgets('ordinary users are denied at every direct Module 8 route', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        authStateProvider.overrideWithValue(
          AsyncData(
            UserModel(
              uid: 'ordinary-user',
              email: 'reader@example.com',
              emailVerified: true,
              createdAt: DateTime.utc(2026),
            ),
          ),
        ),
        profileExistsProvider.overrideWithValue(const AsyncData(true)),
        disclaimerAcceptedProvider.overrideWithValue(const AsyncData(true)),
        isAdminProvider.overrideWithValue(const AsyncData(false)),
      ],
    );
    addTearDown(container.dispose);

    final router = container.read(appRouterProvider);
    addTearDown(router.dispose);
    router.go('/admin/dashboard');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );

    for (final path in [
      '/admin/dashboard',
      '/admin/risk-override',
      '/admin/content',
      '/admin/content/add',
      '/admin/content/edit',
      '/admin/users',
      '/admin/users/detail',
      '/admin/activity-log',
    ]) {
      router.go(path);
      await tester.pumpAndSettle();
      expect(find.byType(NotAuthorizedView), findsOneWidget, reason: path);
      expect(find.byType(AdminBottomNavBar), findsNothing, reason: path);
    }
  });
}
