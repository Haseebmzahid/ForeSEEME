import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import '../../features/medication/domain/services/notification_identity.dart';
import '../../features/medication/domain/services/medication_notification_action.dart';

class LocalNotificationService {
  LocalNotificationService._();

  static const String _medicationChannelId = 'medication_reminders';
  static const String _medicationChannelName = 'Medication Reminders';
  static const String _medicationChannelDescription =
      'Daily reminders to take scheduled medications';

  /// A second, lower-importance channel for the coaching layer (recovery
  /// nudges, celebrations, weekly reflections, adaptive coaching) — kept
  /// separate from [_medicationChannelId] so a user can mute the "extra"
  /// messages in system settings while keeping the primary reminder
  /// (Sprint UX-M2.5, Phase 2: five distinct categories).
  static const String _coachingChannelId = 'medication_coaching';
  static const String _coachingChannelName = 'Health Coaching';
  static const String _coachingChannelDescription =
      'Encouragement, recovery nudges, celebrations, and weekly reflections';

  /// The maximum reminders a single medication can ever have
  /// ([MedicationFrequency.thriceDaily]) — the ID-cancellation loop's bound.
  static const int maxRemindersPerMedication = 3;

  static final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  /// The single app-wide plugin instance, for callers outside this class that
  /// need to show/schedule on their own channel without re-initialising the
  /// plugin (e.g. `LocalNotificationAlertPresenter` in `features/alerts`,
  /// which owns the separate `risk_alerts` channel). Safe to read before
  /// [initialize] has run — [_notificationsPlugin] is created eagerly.
  static FlutterLocalNotificationsPlugin get plugin => _notificationsPlugin;

  static Future<void>? _initialization;
  static String? _configuredTimeZone;
  static NotificationResponse? _launchResponse;
  static Future<MedicationActionEvent?>? _launchAction;
  static const _deliveryChannel = MethodChannel(
    'fyp_foreseeme/medication_delivery',
  );
  // Buffer native callbacks during Firebase startup, before the app subscribes.
  static final _actions = StreamController<Future<MedicationActionEvent?>>();
  static Stream<Future<MedicationActionEvent?>> get onMedicationAction =>
      _actions.stream;

  static const _actionCategory = 'medication-dose-v1';
  static const _iosActions = [
    MedicationNotificationAction.taken,
    MedicationNotificationAction.snooze10,
    MedicationNotificationAction.snooze20,
    MedicationNotificationAction.snooze30,
  ];
  static const _androidActions = [
    MedicationNotificationAction.taken,
    MedicationNotificationAction.snooze10,
    MedicationNotificationAction.snoozeMenu,
  ];

  @visibleForTesting
  static DarwinNotificationCategory get medicationActionCategory =>
      DarwinNotificationCategory(
        _actionCategory,
        actions: [
          for (final action in _iosActions)
            DarwinNotificationAction.plain(
              action.id,
              action.label,
              options: {DarwinNotificationActionOption.foreground},
            ),
        ],
      );

  /// Broadcasts the `payload` of every notification tap received while the
  /// app process is alive (foreground or backgrounded-but-running). A
  /// terminated-app launch tap is *not* delivered here — use
  /// [consumeLaunchPayload] once, after the router is ready, instead (mirrors
  /// how `PushMessagingService.getInitialMessage()` handles the FCM
  /// equivalent).
  static final StreamController<String> _tapController =
      StreamController<String>.broadcast();

  static const pushPayloadPrefix = 'foreseeme-push-v1:';
  static const _medicationCategories = {
    'action',
    'recovery',
    'celebration',
    'reflection',
    'coaching',
  };

  static String? _medicationCategory(String? payload) {
    if (_medicationCategories.contains(payload)) return payload;
    if (payload == null || !payload.startsWith('{')) return null;
    try {
      final data = jsonDecode(payload);
      if (data is Map &&
          data['owner'] == 'medication_v1' &&
          _medicationCategories.contains(data['category'])) {
        return data['category'] as String;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  @visibleForTesting
  static ({String title, String body}) medicationSurfaceCopy(
    String title,
    String body,
    String payload, {
    required bool daily,
  }) {
    final category = _medicationCategory(payload);
    if (daily || category == 'action') {
      return (
        title: 'Medication reminder',
        body: 'It’s time for a scheduled dose. Open ForeSeeMe for details.',
      );
    }
    if (category == 'coaching' || category == 'reflection') {
      return (
        title: 'Medication insight',
        body: 'Open ForeSeeMe to see your medication insights.',
      );
    }
    return (title: title, body: body);
  }

  /// Clear notifications registered before the private entry point and
  /// neutral copy. The schedule ledger retains ownership and future snoozes.
  static Future<void> removeLegacyMedicationNotifications() async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return;
    final ids = <int>{
      for (final request in await plugin.pendingNotificationRequests())
        if (_medicationCategory(request.payload) != null) request.id,
    };
    if (Platform.isAndroid) {
      for (final item in await plugin.getActiveNotifications()) {
        final id = item.id;
        if (id != null &&
            (item.channelId == _medicationChannelId ||
                item.channelId == _coachingChannelId)) {
          ids.add(id);
        }
      }
    } else {
      final delivered = await _deliveryChannel.invokeListMethod<Object?>(
        'deliveredNotifications',
      );
      for (final item in delivered ?? []) {
        if (item is Map && item['id'] is int) ids.add(item['id'] as int);
      }
    }
    for (final id in ids) {
      await plugin.cancel(id: id);
    }
  }

  static Stream<String> get onNotificationTapped => _tapController.stream.where(
    (payload) => !payload.startsWith(pushPayloadPrefix),
  );

  static Stream<String> get onPushNotificationTapped => _tapController.stream
      .where((payload) => payload.startsWith(pushPayloadPrefix));

  static Future<void> initialize() => _initialization ??= _initialize();

  static Future<void> _initialize() async {
    await _configureLocalTimeZone();

    const androidInitSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );

    final darwinInitSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
      notificationCategories: [medicationActionCategory],
    );

    final initSettings = InitializationSettings(
      android: androidInitSettings,
      iOS: darwinInitSettings,
      macOS: const DarwinInitializationSettings(),
    );

    await _notificationsPlugin.initialize(
      settings: initSettings,
      onDidReceiveNotificationResponse: _handleNotificationResponse,
    );
    final launch = await _notificationsPlugin.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp == true) {
      _launchResponse = launch?.notificationResponse;
      final response = _launchResponse;
      if (response != null) _launchAction = _actionEvent(response);
    }
    await _createMedicationReminderChannel();
    await _createCoachingChannel();
    await _requestAndroidPermissions();
  }

  static void _handleNotificationResponse(NotificationResponse response) {
    if (response.notificationResponseType ==
        NotificationResponseType.selectedNotificationAction) {
      _actions.add(_actionEvent(response));
      return;
    }
    final payload = bodyTapPayload(response);
    if (payload != null) _tapController.add(payload);
  }

  @visibleForTesting
  static String? bodyTapPayload(NotificationResponse? response) {
    final payload = response?.payload;
    if (response?.notificationResponseType !=
            NotificationResponseType.selectedNotification ||
        payload == null ||
        payload.isEmpty) {
      return null;
    }
    return payload;
  }

  @visibleForTesting
  static Future<MedicationActionEvent?> parseMedicationAction(
    NotificationResponse response,
    Future<DateTime?> Function() lookupDelivery,
  ) async {
    final action = MedicationNotificationAction.parse(response.actionId);
    final payload = response.payload;
    final id = response.id;
    if (response.notificationResponseType !=
            NotificationResponseType.selectedNotificationAction ||
        action == null ||
        payload == null ||
        id == null ||
        MedicationReminderPayload.parse(payload) == null) {
      return null;
    }
    return MedicationActionEvent(
      action: action,
      payload: payload,
      notificationId: id,
      deliveredAt: await lookupDelivery(),
    );
  }

  static Future<MedicationActionEvent?> _actionEvent(
    NotificationResponse response,
  ) => parseMedicationAction(response, () async {
    try {
      final millis = await _deliveryChannel.invokeMethod<int>('deliveryTime', {
        'id': response.id,
        'action': response.actionId,
        'payload': response.payload,
      });
      if (millis == null) return null;
      final payload = jsonDecode(response.payload!) as Map;
      if (payload['daily'] == true) {
        // A repeating alarm has only a wall-clock slot in its static payload.
        // Reject an occurrence if the phone has moved to a different zone.
        final zone = await FlutterTimezone.getLocalTimezone();
        if (payload['zone'] != zone.identifier) return null;
      }
      return DateTime.fromMillisecondsSinceEpoch(millis);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  });

  static Future<MedicationActionEvent?> consumeLaunchAction() async {
    await _ensureInitialized();
    final action = _launchAction;
    _launchAction = null;
    return action == null ? null : await action;
  }

  static Future<String?> consumeLaunchPayload({bool push = false}) async {
    await _ensureInitialized();
    final payload = bodyTapPayload(_launchResponse);
    if (payload == null || payload.startsWith(pushPayloadPrefix) != push) {
      return null;
    }
    _launchResponse = null;
    return payload;
  }

  /// Schedules (or reschedules in place) the primary daily reminder at
  /// [notificationId] with coaching-aware content and an adaptively-tuned
  /// [scheduledTime] — a repeating alarm, guaranteed to fire even if the app
  /// is never reopened. [title]/[body]/[payload] always come from
  /// `MedicationCoachingService` via `MedicationNotificationOrchestrator`
  /// (Sprint UX-M2.5): it's the single source of truth for notification
  /// content, used for the very first scheduling as well as every refresh.
  static Future<void> scheduleDailyWithContent({
    required int notificationId,
    required String title,
    required String body,
    required DateTime scheduledTime,
    required String payload,
  }) async {
    await _ensureInitialized();
    final copy = medicationSurfaceCopy(title, body, payload, daily: true);
    await _zonedScheduleDaily(
      notificationId: notificationId,
      title: copy.title,
      body: copy.body,
      scheduledDate: _nextDailyInstance(scheduledTime),
      payload: payload,
      scheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
    );
  }

  /// Schedules a one-off coaching notification or an actionable dose snooze.
  static Future<void> scheduleOnce({
    required int notificationId,
    required String title,
    required String body,
    required DateTime scheduledTime,
    required String payload,
  }) async {
    await _ensureInitialized();
    final details = scheduledNotificationDetails(payload, daily: false);
    final copy = medicationSurfaceCopy(title, body, payload, daily: false);
    if (!scheduledTime.isAfter(DateTime.now())) {
      if (details.android?.actions != null) {
        throw StateError('The snooze delivery time has passed.');
      }
      await _notificationsPlugin.cancel(id: notificationId);
      return;
    }

    final zoned = tz.TZDateTime.from(scheduledTime, tz.local);
    try {
      await _notificationsPlugin.zonedSchedule(
        id: notificationId,
        title: copy.title,
        body: copy.body,
        scheduledDate: zoned,
        notificationDetails: details,
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        payload: payload,
      );
    } on Exception catch (error) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          library: 'notifications',
          context: ErrorDescription(
            'scheduling one-off medication notification',
          ),
        ),
      );
      await _notificationsPlugin.zonedSchedule(
        id: notificationId,
        title: copy.title,
        body: copy.body,
        scheduledDate: zoned,
        notificationDetails: details,
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        payload: payload,
      );
    }
  }

  /// Shows a coaching notification immediately (celebrations).
  static Future<void> showNow({
    required int notificationId,
    required String title,
    required String body,
    required String payload,
  }) async {
    await _ensureInitialized();
    await _notificationsPlugin.show(
      id: notificationId,
      title: title,
      body: body,
      notificationDetails: _notificationDetails(
        channelId: _coachingChannelId,
        channelName: _coachingChannelName,
        channelDescription: _coachingChannelDescription,
      ),
      payload: payload,
    );
  }

  static Future<void> cancelNotification(int notificationId) async {
    await _ensureInitialized();
    await _notificationsPlugin.cancel(id: notificationId);
  }

  static Future<void> cancelMedicationReminders(String medicationId) async {
    await _ensureInitialized();

    for (var i = 0; i < maxRemindersPerMedication; i++) {
      await cancelNotification(
        generateMedicationNotificationId(medicationId, i),
      );
    }
  }

  static Future<void> cancelAllNotifications() async {
    await _ensureInitialized();
    await _notificationsPlugin.cancelAll();
  }

  static int generateMedicationNotificationId(String medicationId, int index) {
    return medicationNotificationId('primary:$medicationId:$index');
  }

  /// Deterministic candidate for coaching notifications. Production scheduling
  /// resolves collisions through the persisted medication ownership ledger;
  /// immediate celebrations use their own persisted allocation range.
  static int generateCoachingNotificationId(String key) {
    return medicationNotificationId('coaching:$key');
  }

  static Future<void> _ensureInitialized() => initialize();

  static Future<void> _configureLocalTimeZone() async {
    tz.initializeTimeZones();

    if (kIsWeb || Platform.isLinux || Platform.isWindows) {
      return;
    }

    final timeZoneInfo = await FlutterTimezone.getLocalTimezone();
    _configuredTimeZone = timeZoneInfo.identifier;
    tz.setLocalLocation(tz.getLocation(timeZoneInfo.identifier));
  }

  static Future<void> _requestAndroidPermissions() async {
    final androidImplementation = _notificationsPlugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();

    await androidImplementation?.requestNotificationsPermission();
    await androidImplementation?.requestExactAlarmsPermission();
  }

  static Future<void> _createMedicationReminderChannel() async {
    const channel = AndroidNotificationChannel(
      _medicationChannelId,
      _medicationChannelName,
      description: _medicationChannelDescription,
      importance: Importance.high,
    );

    await _notificationsPlugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(channel);
  }

  static Future<void> _createCoachingChannel() async {
    const channel = AndroidNotificationChannel(
      _coachingChannelId,
      _coachingChannelName,
      description: _coachingChannelDescription,
      importance: Importance.defaultImportance,
    );

    await _notificationsPlugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(channel);
  }

  static NotificationDetails _notificationDetails({
    String channelId = _medicationChannelId,
    String channelName = _medicationChannelName,
    String channelDescription = _medicationChannelDescription,
    bool actionable = false,
  }) {
    return NotificationDetails(
      android: AndroidNotificationDetails(
        channelId,
        channelName,
        channelDescription: channelDescription,
        importance: Importance.high,
        priority: Priority.high,
        category: AndroidNotificationCategory.reminder,
        actions: actionable
            ? [
                for (final action in _androidActions)
                  AndroidNotificationAction(
                    action.id,
                    action.label,
                    showsUserInterface: true,
                    cancelNotification: false,
                  ),
              ]
            : null,
      ),
      iOS: DarwinNotificationDetails(
        categoryIdentifier: actionable ? _actionCategory : null,
      ),
      macOS: const DarwinNotificationDetails(),
    );
  }

  @visibleForTesting
  static NotificationDetails scheduledNotificationDetails(
    String payload, {
    required bool daily,
  }) {
    final actionable = MedicationReminderPayload.parse(payload)?.daily == daily;
    if (daily || actionable) {
      return _notificationDetails(actionable: actionable);
    }
    return _notificationDetails(
      channelId: _coachingChannelId,
      channelName: _coachingChannelName,
      channelDescription: _coachingChannelDescription,
    );
  }

  static Future<void> _zonedScheduleDaily({
    required int notificationId,
    required String title,
    required String body,
    required tz.TZDateTime scheduledDate,
    required String payload,
    required AndroidScheduleMode scheduleMode,
  }) async {
    final details = scheduledNotificationDetails(payload, daily: true);
    final zone = _configuredTimeZone;
    final dailyPayload = details.android?.actions != null && zone != null
        ? jsonEncode({
            ...jsonDecode(payload) as Map<String, dynamic>,
            'zone': zone,
          })
        : payload;
    try {
      await _notificationsPlugin.zonedSchedule(
        id: notificationId,
        title: title,
        body: body,
        scheduledDate: scheduledDate,
        notificationDetails: details,
        androidScheduleMode: scheduleMode,
        matchDateTimeComponents: DateTimeComponents.time,
        payload: dailyPayload,
      );
    } on Exception catch (error) {
      if (scheduleMode != AndroidScheduleMode.exactAllowWhileIdle) {
        rethrow;
      }

      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          library: 'notifications',
          context: ErrorDescription(
            'scheduling exact medication reminder; falling back to inexact',
          ),
        ),
      );

      debugPrint(
        'Medication reminder exact scheduling failed. '
        'notificationId=$notificationId, '
        'scheduledTime=${scheduledDate.toIso8601String()}.',
      );
      debugPrint(
        'Falling back to inexactAllowWhileIdle scheduling for '
        'notificationId=$notificationId.',
      );

      await _zonedScheduleDaily(
        notificationId: notificationId,
        title: title,
        body: body,
        scheduledDate: scheduledDate,
        payload: payload,
        scheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      );
    }
  }

  static tz.TZDateTime _nextDailyInstance(DateTime scheduledTime) {
    final now = tz.TZDateTime.now(tz.local);
    var scheduledDate = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      scheduledTime.hour,
      scheduledTime.minute,
    );

    if (!scheduledDate.isAfter(now)) {
      scheduledDate = scheduledDate.add(const Duration(days: 1));
    }

    return scheduledDate;
  }
}
