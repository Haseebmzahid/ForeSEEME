import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:fyp_foreseeme/core/services/local_notification_service.dart';

import 'package:fyp_foreseeme/features/alerts/domain/models/incoming_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/notification_permission_status.dart';
import 'package:fyp_foreseeme/features/alerts/domain/services/alert_presenter.dart';

/// Foreground display via `flutter_local_notifications` on a dedicated **Risk
/// Alerts** channel (separate from medication reminders).
///
/// [plugin] is `LocalNotificationService.plugin` in production (wired in
/// `alertPresenterProvider`) — the *same* app-wide plugin instance the
/// medication reminder path initialises, not a second one. This presenter
/// never calls `.initialize()`; it only ensures its own channel exists and
/// shows on it, so the medication path's registered tap handler and Android
/// activity binding are untouched. The payload carries the recipient and
/// reference needed to resolve the signed-in user's inbox item.
class LocalNotificationAlertPresenter implements AlertPresenter {
  LocalNotificationAlertPresenter({
    FlutterLocalNotificationsPlugin? plugin,
    bool Function(String? uid)? isCurrentRecipient,
  }) : _plugin = plugin ?? LocalNotificationService.plugin,
       _isCurrentRecipient = isCurrentRecipient;

  final FlutterLocalNotificationsPlugin _plugin;
  final bool Function(String? uid)? _isCurrentRecipient;

  static bool get supportsLocalRiskAlerts =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  static Future<NotificationPermissionStatus> requestPermission() async {
    final plugin = LocalNotificationService.plugin;
    final android = plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    final ios = plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >();
    if (ios != null) {
      await ios.requestPermissions(alert: true, badge: true, sound: true);
      final settings = await ios.checkPermissions();
      if (settings?.isProvisionalEnabled == true) {
        return NotificationPermissionStatus.provisional;
      }
      return _permissionResult(settings?.isEnabled == true);
    }
    return _permissionResult(
      await android?.requestNotificationsPermission() == true,
    );
  }

  static NotificationPermissionStatus _permissionResult(bool granted) => granted
      ? NotificationPermissionStatus.granted
      : NotificationPermissionStatus.denied;

  static Future<bool> canPostRiskAlerts() async {
    final plugin = LocalNotificationService.plugin;
    final android = plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android != null) {
      if (await android.areNotificationsEnabled() != true) return false;
      final channels = await android.getNotificationChannels();
      return !(channels ?? []).any(
        (channel) =>
            channel.id == channelId && channel.importance == Importance.none,
      );
    }
    final settings = await plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >()
        ?.checkPermissions();
    return settings?.isEnabled == true ||
        settings?.isProvisionalEnabled == true;
  }

  /// Android notification channel for risk alerts. Referenced by the FCM
  /// default-channel manifest meta-data so background pushes use it too.
  static const String channelId = 'risk_alerts';
  static const String channelName = 'Risk Alerts';
  static const String channelDescription =
      'Environmental disease risk alerts for your city';

  bool _channelReady = false;

  Future<void> _ensureChannel() async {
    if (_channelReady) return;
    const channel = AndroidNotificationChannel(
      channelId,
      channelName,
      description: channelDescription,
      importance: Importance.high,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(channel);
    _channelReady = true;
  }

  @override
  Future<void> showForegroundAlert(IncomingAlert alert) async {
    await _ensureChannel();
    const disclaimer = 'Health awareness only — not a medical diagnosis.';
    final incoming = alert.body?.trim() ?? '';
    final body = incoming.startsWith('$disclaimer ') || incoming == disclaimer
        ? incoming
        : '$disclaimer $incoming'.trimRight();
    if (_isCurrentRecipient?.call(alert.data['recipientUid']) == false) {
      throw StateError('The notification recipient changed');
    }
    await _plugin.show(
      id:
          alert.notificationId ??
          ((alert.messageId?.hashCode ??
                  DateTime.now().millisecondsSinceEpoch) &
              0x7fffffff),
      title: alert.title ?? 'Health alert',
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDescription,
          importance: Importance.high,
          priority: Priority.high,
          visibility: NotificationVisibility.private,
          onlyAlertOnce: true,
        ),
      ),
      payload:
          '${LocalNotificationService.pushPayloadPrefix}${jsonEncode(alert.data)}',
    );
  }
}
