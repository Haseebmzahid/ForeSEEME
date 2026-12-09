// Flutter bootstrap and application-wide wiring for Firebase, Riverpod, routing and notification entry points.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'core/routes/app_router.dart';
import 'core/theme/foreseeme_palette.dart';
import 'core/theme/foreseeme_theme.dart';
import 'core/theme/theme_provider.dart';
import 'core/services/local_notification_service.dart';
import 'core/services/platform_config_service.dart';
import 'features/alerts/presentation/alerts_providers.dart';
import 'features/alerts/presentation/notification_inbox_providers.dart';
import 'features/auth/presentation/auth_providers.dart';
import 'features/auth/presentation/auth_state.dart';
import 'features/medication/presentation/notification_refresh_provider.dart';
import 'features/medication/domain/services/medication_notification_action.dart';
import 'features/medication/presentation/notification_action_provider.dart';
import 'features/medication/presentation/services/medication_notification_action_handler.dart';
import 'features/resources/presentation/nearby_hospitals_providers.dart';
import 'firebase_options.dart';

// Initialize the platform services before creating the Riverpod scope. The application state then wires notification entry points to routing.
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize local notifications service
  await LocalNotificationService.initialize();
  final preferences = await SharedPreferences.getInstance();
  const migration = 'medication_notification_private_copy_v1';
  if (preferences.getBool(migration) != true) {
    try {
      await LocalNotificationService.removeLegacyMedicationNotifications();
      await preferences.setBool(migration, true);
    } on PlatformException {
      // Retry next launch if the native notification inventory was unavailable.
    }
  }

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  if (kIsWeb) {
    await FirebaseAuth.instance.setPersistence(Persistence.NONE);
  }

  // Resolve the Maps/Places key once (dart-define → native manifest) so the
  // Nearby Hospitals feature reuses the already-configured key at runtime.
  final mapsApiKey = await resolveMapsApiKey();

  runApp(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        placesApiKeyProvider.overrideWithValue(mapsApiKey),
      ],
      child: const ForeSeeMeApp(),
    ),
  );
}

class ForeSeeMeApp extends ConsumerStatefulWidget {
  const ForeSeeMeApp({super.key});

  @override
  ConsumerState<ForeSeeMeApp> createState() => _ForeSeeMeAppState();
}

class _ForeSeeMeAppState extends ConsumerState<ForeSeeMeApp>
    with WidgetsBindingObserver {
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  late final _medicationActions = MedicationNotificationActionHandler(
    responses: LocalNotificationService.onMedicationAction,
    consumeLaunch: LocalNotificationService.consumeLaunchAction,
    process: _processMedicationAction,
  );
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Start FCM message handling once the first frame (and router) are ready,
    // so a terminated-launch tap can be routed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(fcmMessageHandlerProvider).start();
      unawaited(_openLocalPush());
      _syncPushRegistration();
      ref
          .read(localRiskAlertSynchronizerProvider)
          ?.setActive(
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
          );
      // Same pattern for medication-notification taps (Sprint UX-M2.5,
      // Phase 6) — a separate handler, its own deep-link vocabulary.
      ref.read(medicationNotificationTapHandlerProvider).start();
      _medicationActions.start();
    });
  }

  Future<void> _processMedicationAction(MedicationActionEvent event) async {
    if (!mounted) return;
    final feedback = await ref
        .read(medicationNotificationActionProvider)
        .process(event, chooseSnooze: _chooseSnooze);
    if (!mounted || feedback == MedicationActionFeedback.dismissed) return;
    _messenger.currentState?.showSnackBar(
      SnackBar(content: Text(feedback.message)),
    );
  }

  Future<MedicationNotificationAction?> _chooseSnooze() async {
    // Let the router finish the frame that restores the verified session
    // before presenting a dialog on its root navigator.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return null;
    final navigator = ref.read(appRouterProvider).routerDelegate.navigatorKey;
    final overlay = navigator.currentState?.overlay;
    if (overlay == null) return null;
    return showDialog<MedicationNotificationAction>(
      context: overlay.context,
      builder: (context) => SimpleDialog(
        title: const Text('Snooze reminder'),
        children: [
          for (final action in const [
            MedicationNotificationAction.snooze20,
            MedicationNotificationAction.snooze30,
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, action),
              child: Text(action.label),
            ),
        ],
      ),
    );
  }

  Future<void> _openLocalPush() async {
    final payload = await LocalNotificationService.consumeLaunchPayload(
      push: true,
    );
    if (mounted && payload != null) {
      await ref
          .read(fcmMessageHandlerProvider)
          .openLocalPayload(
            payload.substring(
              LocalNotificationService.pushPayloadPrefix.length,
            ),
            restoring: true,
          );
    }
  }

  void _syncPushRegistration() {
    unawaited(
      ref.read(alertsControllerProvider.notifier).syncGrantedPermission(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _syncPushRegistration();
    ref
        .read(localRiskAlertSynchronizerProvider)
        ?.setActive(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _medicationActions.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the auth-scoped registration listener active across routed screens.
    ref.listen(alertsControllerProvider, (_, _) {});
    ref.watch(notificationInboxCaptureProvider);
    ref.watch(medicationSnoozeSessionProvider);
    ref.listen(authNotifierProvider, (_, state) {
      if (state is AuthStateLogoutUnconfirmed) {
        _messenger.currentState?.showSnackBar(
          SnackBar(content: Text(state.message)),
        );
      }
    });
    final router = ref.watch(appRouterProvider);
    final themeMode = ref.watch(themeNotifierProvider);

    return MaterialApp.router(
      title: 'ForeSeeMe',
      theme: ForeSeeMeTheme.light,
      darkTheme: ForeSeeMeTheme.dark,
      themeMode: themeMode,
      scaffoldMessengerKey: _messenger,
      builder: _applyThemeChrome,
      routerConfig: router,
      debugShowCheckedModeBanner: false,
    );
  }
}

/// Root theme bridge, applied once above the router.
///
/// Applies the ForeSeeMe status-/navigation-bar overlay globally (via an
/// [AnnotatedRegion]) so system chrome switches live with the theme — even on
/// screens that have no [AppBar] to carry `systemOverlayStyle`.
Widget _applyThemeChrome(BuildContext context, Widget? child) {
  final brightness = Theme.of(context).brightness;
  return AnnotatedRegion<SystemUiOverlayStyle>(
    value: ForeSeeMeTheme.overlayStyleFor(ForeSeeMePalette.of(brightness)),
    child: child ?? const SizedBox.shrink(),
  );
}
