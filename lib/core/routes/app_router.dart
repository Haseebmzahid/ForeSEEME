// Central route table and redirects for authentication, onboarding and the signed-in feature shells.
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fyp_foreseeme/core/widgets/app_motion.dart';
import 'package:fyp_foreseeme/features/disease_explorer/presentation/disease_explorer_screen.dart';

import 'package:fyp_foreseeme/features/auth/presentation/auth_providers.dart';
import 'package:fyp_foreseeme/features/auth/presentation/login_screen.dart';
import 'package:fyp_foreseeme/features/auth/presentation/register_screen.dart';
import 'package:fyp_foreseeme/features/auth/presentation/forgot_password_screen.dart';
import 'package:fyp_foreseeme/features/auth/presentation/verify_email_screen.dart';

import 'package:fyp_foreseeme/features/health_profile/presentation/health_profile_providers.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/disclaimer_acceptance_screen.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/disclaimer_providers.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/health_profile_screen.dart';
import 'package:fyp_foreseeme/features/health_profile/presentation/profile_ready_screen.dart';

import 'package:fyp_foreseeme/features/dashboard/presentation/dashboard_screen.dart';
import 'package:fyp_foreseeme/core/routes/splash_screen.dart';
import 'package:fyp_foreseeme/core/routes/app_shell.dart';
import 'package:fyp_foreseeme/features/medication/domain/models/medication_model.dart';
import 'package:fyp_foreseeme/features/medication/presentation/medication_screen.dart';
import 'package:fyp_foreseeme/features/medication/presentation/add_medication_screen.dart';
import 'package:fyp_foreseeme/features/medication/presentation/check_in_screen.dart';
import 'package:fyp_foreseeme/features/medication/presentation/adherence_history_screen.dart';

import 'package:fyp_foreseeme/features/resources/presentation/article_screen.dart';
import 'package:fyp_foreseeme/features/resources/presentation/emergency_resources_screen.dart';
import 'package:fyp_foreseeme/features/resources/presentation/saved_articles_screen.dart';
import 'package:fyp_foreseeme/features/resources/presentation/resource_center_screen.dart';
import 'package:fyp_foreseeme/features/profile/presentation/profile_screen.dart';
import 'package:fyp_foreseeme/features/risk/presentation/screens/risk_map_screen.dart';
import 'package:fyp_foreseeme/features/risk/presentation/screens/risk_details_screen.dart';
import 'package:fyp_foreseeme/features/risk/presentation/screens/comparison_screen.dart';
import 'package:fyp_foreseeme/features/resources/presentation/nearby_care_tracking.dart';
import 'package:fyp_foreseeme/features/resources/presentation/nearby_hospitals_screen.dart';
import 'package:fyp_foreseeme/features/resources/presentation/widgets/hospitals_map_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/notification_permission_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/notification_settings_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alert_inbox_screen.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/geospatial_timeline_screen.dart';
import 'package:fyp_foreseeme/features/insights/presentation/health_intelligence_screen.dart';
import 'package:fyp_foreseeme/features/insights/presentation/model_transparency_screen.dart';
import 'package:fyp_foreseeme/features/insights/presentation/weekly_report_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_activity_log_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_article_form_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_content_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_override_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_shell.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_user_detail_screen.dart';
import 'package:fyp_foreseeme/features/admin/presentation/admin_users_screen.dart';
import 'package:fyp_foreseeme/features/auth/domain/models/user_directory_entry.dart';
import 'package:fyp_foreseeme/features/resources/domain/models/resource_article.dart';

/// Shared page for Sprint-3/4 pushed routes — a consistent, reduced-motion-aware
/// fade-through transition (see [AppMotion.pageTransition]). Routes, paths and
/// redirects are unchanged; this only styles how a page animates in.
CustomTransitionPage<void> _motionPage(GoRouterState state, Widget child) {
  return CustomTransitionPage<void>(
    key: state.pageKey,
    transitionDuration: AppMotion.page,
    reverseTransitionDuration: AppMotion.page,
    transitionsBuilder: AppMotion.pageTransition,
    child: child,
  );
}

final GlobalKey<NavigatorState> _rootNavigatorKey = GlobalKey<NavigatorState>();
final GlobalKey<NavigatorState> _shellNavigatorDashboardKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellDashboard');
final GlobalKey<NavigatorState> _shellNavigatorCheckInKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellCheckIn');
final GlobalKey<NavigatorState> _shellNavigatorMedsKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellMeds');
final GlobalKey<NavigatorState> _shellNavigatorResourcesKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellResources');
final GlobalKey<NavigatorState> _shellNavigatorProfileKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellProfile');
final GlobalKey<NavigatorState> _shellNavigatorAdminDashboardKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellAdminDashboard');
final GlobalKey<NavigatorState> _shellNavigatorAdminOverrideKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellAdminOverride');
final GlobalKey<NavigatorState> _shellNavigatorAdminContentKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellAdminContent');
final GlobalKey<NavigatorState> _shellNavigatorAdminUsersKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellAdminUsers');
final GlobalKey<NavigatorState> _shellNavigatorAdminLogsKey =
    GlobalKey<NavigatorState>(debugLabel: 'shellAdminLogs');

class _RouterRefreshNotifier extends ChangeNotifier {
  void refresh() => notifyListeners();
}

// Read the current onboarding and access state when resolving routes. The refresh notifier prompts GoRouter to reevaluate as that state changes.
final appRouterProvider = Provider<GoRouter>((ref) {
  final refreshNotifier = _RouterRefreshNotifier();

  ref.listen(
    authStateProvider,
    (previous, next) => refreshNotifier.refresh(),
    fireImmediately: true,
  );
  ref.listen(
    profileExistsProvider,
    (previous, next) => refreshNotifier.refresh(),
    fireImmediately: true,
  );
  ref.listen(disclaimerAcceptedProvider, (_, _) => refreshNotifier.refresh());

  ref.onDispose(refreshNotifier.dispose);

  return GoRouter(
    navigatorKey: _rootNavigatorKey,
    initialLocation: '/',
    refreshListenable: refreshNotifier,
    redirect: (context, state) {
      final location = state.matchedLocation;
      if (const {
        '/emergency',
        '/emergency/nearby',
        '/emergency/nearby/map',
      }.contains(location)) {
        return null;
      }
      // Emergency routes are resolved above before the signed-in onboarding checks begin.
      final authState = ref.read(authStateProvider);
      const verificationPath = '/verify-email';

      final isAuthRoute =
          location == '/login' ||
          location == '/register' ||
          location == '/forgot-password';

      // `/health-profile` serves two jobs: the first-run completion gate the
      // redirects below enforce, and Profile's pushed "edit my health profile"
      // detail screen (which passes `isEditMode`). Only the gate is a
      // root-level flow. Without this distinction the "you already have a
      // profile" rule below sent every edit straight back to /home, replacing
      // the pushed route and taking Profile off the stack with it.
      final isHealthProfileEdit =
          state.extra is Map && (state.extra! as Map)['isEditMode'] == true;

      if (authState.isLoading) {
        debugPrint(
          'AppRouter: Auth is loading, redirecting to / or null (splash).',
        );
        return location == '/' ? null : '/';
      }

      final isAuthenticated = authState.value != null;

      if (!isAuthenticated) {
        debugPrint(
          'AppRouter: User not authenticated, redirecting to /login (unless already on auth route).',
        );
        return isAuthRoute ? null : '/login';
      }

      if (authState.value?.emailVerified != true) {
        return location == verificationPath || location == '/forgot-password'
            ? null
            : verificationPath;
      }

      final profileState = ref.read(profileExistsProvider);
      // The save confirmation carries local presentation data only. It can
      // render while the committed profile is being re-read.
      if (location == '/profile-ready' && state.extra is Map) return null;
      if (profileState.isLoading) {
        debugPrint(
          'AppRouter: Profile is loading, redirecting to / or null (splash).',
        );
        return location == '/' ? null : '/';
      }

      final hasProfile = profileState.value ?? false;

      if (isAuthenticated && !hasProfile) {
        debugPrint(
          'AppRouter: Authenticated but no profile, redirecting to /health-profile.',
        );
        if (location == '/health-profile') return null;
        return '/health-profile';
      }

      if (isAuthenticated && hasProfile) {
        const disclaimerPath = '/health-disclaimer';
        final acceptance = ref.read(disclaimerAcceptedProvider);
        final accepted =
            !acceptance.isLoading &&
            !acceptance.hasError &&
            acceptance.value == true;
        final isOnboarding =
            location == '/profile-ready' ||
            location == '/notifications/permission';
        // The separate AdminShell independently enforces the Module 8 claim
        // and MFA checks. It is not the user-facing Risk Dashboard.
        if (location.startsWith('/admin/')) return null;
        if (!accepted) {
          return location == disclaimerPath || isOnboarding
              ? null
              : disclaimerPath;
        }
        if (isAuthRoute ||
            location == verificationPath ||
            location == disclaimerPath ||
            (location == '/health-profile' && !isHealthProfileEdit) ||
            location == '/') {
          debugPrint(
            'AppRouter: Authenticated with profile, redirecting to /home.',
          );
          return '/home';
        }
      }

      debugPrint('AppRouter: No redirect needed, staying on $location');
      return null;
    },
    routes: [
      GoRoute(
        path: '/emergency',
        builder: (_, _) => const EmergencyResourcesScreen(),
        routes: [
          GoRoute(
            path: 'nearby',
            builder: (_, _) =>
                const NearbyHospitalsScreen(publicDirectory: true),
            routes: [
              GoRoute(
                path: 'map',
                redirect: (_, state) => state.extra is NearbyCareMapArguments
                    ? null
                    : '/emergency/nearby',
                builder: (_, state) => NearbyCareTrackedMap(
                  arguments: state.extra as NearbyCareMapArguments,
                ),
              ),
            ],
          ),
        ],
      ),
      GoRoute(path: '/', builder: (context, state) => const SplashScreen()),
      GoRoute(
        path: '/health-disclaimer',
        builder: (context, state) => const DisclaimerAcceptanceScreen(),
      ),
      GoRoute(path: '/login', builder: (context, state) => const LoginScreen()),
      GoRoute(
        path: '/register',
        builder: (context, state) => const RegisterScreen(),
      ),
      GoRoute(
        path: '/forgot-password',
        builder: (context, state) => const ForgotPasswordScreen(),
      ),
      GoRoute(
        path: '/verify-email',
        builder: (context, state) => const VerifyEmailScreen(),
      ),
      GoRoute(
        path: '/health-profile',
        builder: (context, state) {
          final extra = state.extra;
          final isEditMode = extra is Map && extra['isEditMode'] == true;
          return HealthProfileScreen(isEditMode: isEditMode);
        },
      ),
      GoRoute(
        path: '/profile-ready',
        pageBuilder: (context, state) {
          final extra = state.extra;
          final city = extra is Map ? extra['city'] as String? : null;
          final conditions = extra is Map
              ? (extra['conditions'] as List?)?.cast<String>()
              : null;
          return _motionPage(
            state,
            ProfileReadyScreen(
              city: city ?? '',
              conditions: conditions ?? const [],
            ),
          );
        },
      ),
      GoRoute(
        path: '/risk-map',
        pageBuilder: (context, state) =>
            _motionPage(state, const RiskMapScreen()),
      ),
      GoRoute(
        path: '/risk-details',
        pageBuilder: (context, state) =>
            _motionPage(state, const RiskDetailsScreen()),
      ),
      GoRoute(
        path: '/compare',
        pageBuilder: (context, state) =>
            _motionPage(state, const ComparisonScreen()),
      ),
      GoRoute(
        path: '/disease-explorer',
        pageBuilder: (context, state) => _motionPage(
          state,
          DiseaseExplorerScreen(initialCity: state.uri.queryParameters['city']),
        ),
      ),
      GoRoute(
        path: '/nearby-hospitals',
        pageBuilder: (context, state) =>
            _motionPage(state, const NearbyHospitalsScreen()),
        routes: [
          GoRoute(
            path: 'map',
            redirect: (_, state) => state.extra is NearbyCareMapArguments
                ? null
                : '/nearby-hospitals',
            pageBuilder: (context, state) => _motionPage(
              state,
              NearbyCareTrackedMap(
                arguments: state.extra as NearbyCareMapArguments,
              ),
            ),
          ),
        ],
      ),
      GoRoute(
        path: '/notifications/permission',
        pageBuilder: (context, state) =>
            _motionPage(state, const NotificationPermissionScreen()),
      ),
      GoRoute(
        path: '/notifications/settings',
        pageBuilder: (context, state) =>
            _motionPage(state, const NotificationSettingsScreen()),
      ),
      GoRoute(
        path: '/alerts',
        pageBuilder: (context, state) =>
            _motionPage(state, const AlertInboxScreen()),
      ),
      GoRoute(
        // Pushed for a `String?` result (the tapped entry's city) — see
        // RiskMapScreen._openRecentActivity. Part of the map's exploration
        // experience, distinct from the operational /alerts inbox.
        path: '/risk-activity',
        pageBuilder: (context, state) =>
            _motionPage(state, const GeospatialTimelineScreen()),
      ),
      GoRoute(
        // Destination of "Explore Your Health" — the Explainable Health
        // Intelligence screen (Sprint M-EHI) replaced the former Health Insights
        // screen at this path, so existing links/deep-links keep working.
        path: '/health-insights',
        pageBuilder: (context, state) =>
            _motionPage(state, const HealthIntelligenceScreen()),
      ),
      GoRoute(
        path: '/model-transparency',
        pageBuilder: (context, state) =>
            _motionPage(state, const ModelTransparencyScreen()),
      ),
      GoRoute(
        path: '/weekly-report',
        pageBuilder: (context, state) =>
            _motionPage(state, const WeeklyReportScreen()),
      ),
      // Operator-only admin area (Sprint M8.1): its own StatefulShellRoute, so
      // future modules (content management, user management, activity log —
      // SDS FR8.3/8.4/8.5) plug in as new branches without restructuring the
      // shell. Mirrors the main app shell below in shape, not tabs — this one
      // is reached by pushing '/admin/dashboard' from Profile, not from the
      // bottom nav.
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) {
          return AdminShell(navigationShell: navigationShell);
        },
        branches: [
          StatefulShellBranch(
            navigatorKey: _shellNavigatorAdminDashboardKey,
            routes: [
              GoRoute(
                path: '/admin/dashboard',
                builder: (context, state) => const AdminDashboardScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorAdminOverrideKey,
            routes: [
              GoRoute(
                path: '/admin/risk-override',
                builder: (context, state) => const AdminOverrideScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorAdminContentKey,
            routes: [
              GoRoute(
                path: '/admin/content',
                builder: (context, state) => const AdminContentScreen(),
                routes: [
                  GoRoute(
                    path: 'add',
                    pageBuilder: (context, state) =>
                        _motionPage(state, const AdminArticleFormScreen()),
                  ),
                  GoRoute(
                    path: 'edit',
                    redirect: (_, state) => state.extra is ResourceArticle
                        ? null
                        : '/admin/content',
                    pageBuilder: (context, state) => _motionPage(
                      state,
                      AdminArticleFormScreen(
                        article: state.extra as ResourceArticle,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorAdminUsersKey,
            routes: [
              GoRoute(
                path: '/admin/users',
                builder: (context, state) => const AdminUsersScreen(),
                routes: [
                  GoRoute(
                    path: 'detail',
                    redirect: (_, state) => state.extra is UserDirectoryEntry
                        ? null
                        : '/admin/users',
                    pageBuilder: (context, state) => _motionPage(
                      state,
                      AdminUserDetailScreen(
                        entry: state.extra as UserDirectoryEntry,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorAdminLogsKey,
            routes: [
              GoRoute(
                path: '/admin/activity-log',
                builder: (context, state) => const AdminActivityLogScreen(),
              ),
            ],
          ),
        ],
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) {
          return AppShell(navigationShell: navigationShell);
        },
        branches: [
          StatefulShellBranch(
            navigatorKey: _shellNavigatorDashboardKey,
            routes: [
              GoRoute(
                path: '/home',
                builder: (context, state) => const DashboardScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorCheckInKey,
            routes: [
              GoRoute(
                path: '/check-in',
                builder: (context, state) => const DailyCheckInScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorMedsKey,
            routes: [
              GoRoute(
                path: '/medications',
                builder: (context, state) => const MedicationScreen(),
                routes: [
                  GoRoute(
                    path: 'add',
                    builder: (context, state) => const AddMedicationScreen(),
                  ),
                  GoRoute(
                    path: 'edit',
                    builder: (context, state) {
                      final extra = state.extra;
                      final medication = extra is MedicationModel
                          ? extra
                          : null;
                      return AddMedicationScreen(medication: medication);
                    },
                  ),
                ],
              ),
              GoRoute(
                path: '/adherence-history',
                builder: (context, state) => const AdherenceHistoryScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorResourcesKey,
            routes: [
              GoRoute(
                path: '/resources',
                builder: (context, state) => const ResourceCenterScreen(),
                routes: [
                  GoRoute(
                    path: 'saved',
                    pageBuilder: (_, state) =>
                        _motionPage(state, const SavedArticlesScreen()),
                  ),
                  GoRoute(
                    path: 'article/:articleId',
                    pageBuilder: (context, state) => _motionPage(
                      state,
                      ArticleScreen(
                        articleId: state.pathParameters['articleId']!,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: _shellNavigatorProfileKey,
            routes: [
              GoRoute(
                path: '/profile',
                builder: (context, state) => const ProfileScreen(),
              ),
            ],
          ),
        ],
      ),
    ],
  );
});
