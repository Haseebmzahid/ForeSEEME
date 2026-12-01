import 'dart:async';

import '../../domain/services/medication_notification_action.dart';

/// Merges the main-isolate response callback and the cold-launch response.
class MedicationNotificationActionHandler {
  MedicationNotificationActionHandler({
    required this.responses,
    required this.consumeLaunch,
    required this.process,
  });

  final Stream<Future<MedicationActionEvent?>> responses;
  final Future<MedicationActionEvent?> Function() consumeLaunch;
  final Future<void> Function(MedicationActionEvent) process;
  StreamSubscription<void>? _subscription;

  void start() {
    if (_subscription != null) return;
    final launch = consumeLaunch();
    _launchWork = launch.then((event) async {
      if (event != null) await process(event);
    });
    bool launchDuplicateSeen = false;
    _subscription = responses
        .asyncMap((response) async {
          final event = await response;
          final initial = await launch;
          if (event == null) return;
          if (!launchDuplicateSeen &&
              initial != null &&
              initial.notificationId == event.notificationId &&
              initial.action == event.action &&
              initial.payload == event.payload &&
              initial.deliveredAt == event.deliveredAt) {
            launchDuplicateSeen = true;
            return;
          }
          await _launchWork;
          await process(event);
        })
        .listen(null);
  }

  Future<void> _launchWork = Future.value();
  Future<void> get launchWork => _launchWork;

  void dispose() => unawaited(_subscription?.cancel());
}
