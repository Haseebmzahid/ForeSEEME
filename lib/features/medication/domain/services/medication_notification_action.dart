import 'dart:convert';

import '../enums/medication_enums.dart';
import 'dose_state_engine.dart';
import 'notification_identity.dart';

enum MedicationNotificationAction {
  taken('medication.taken', 'Mark as Taken'),
  snooze10('medication.snooze.10', 'Snooze 10 min', 10),
  snooze20('medication.snooze.20', 'Snooze 20 min', 20),
  snooze30('medication.snooze.30', 'Snooze 30 min', 30),
  snoozeMenu('medication.snooze.menu', 'Snooze…');

  const MedicationNotificationAction(this.id, this.label, [this.minutes]);
  final String id;
  final String label;
  final int? minutes;

  static MedicationNotificationAction? parse(String? id) {
    for (final action in values) {
      if (action.id == id) return action;
    }
    return null;
  }
}

class MedicationActionEvent {
  const MedicationActionEvent({
    required this.action,
    required this.payload,
    required this.notificationId,
    required this.deliveredAt,
  });

  final MedicationNotificationAction action;
  final String payload;
  final int notificationId;
  final DateTime? deliveredAt;
}

/// The two actionable kinds of entries in the medication ownership ledger.
class MedicationReminderPayload {
  const MedicationReminderPayload._(
    this.uid,
    this.identity,
    this.medicationId,
    this.slot,
    this.delivery,
    this.originalDose,
  );

  final String uid;
  final String identity;
  final String medicationId;
  final int slot;
  final DateTime delivery;
  final DateTime? originalDose;
  bool get daily => originalDose == null;

  static MedicationReminderPayload? parse(String payload) {
    try {
      final data = jsonDecode(payload);
      if (data is! Map ||
          data['owner'] != 'medication_v1' ||
          data['category'] != 'action') {
        return null;
      }
      final uid = data['uid'];
      final identity = data['identity'];
      if (uid is! String ||
          uid.isEmpty ||
          uid.contains('/') ||
          identity is! String) {
        return null;
      }
      final key = jsonDecode(identity);
      if (key is! List || key.length != 5 || key[0] != uid) return null;
      final medicationId = key[2];
      final slot = int.tryParse(key[3] as String);
      final delivery = DateTime.tryParse(data['time'] as String);
      if (medicationId is! String ||
          medicationId.isEmpty ||
          medicationId.contains('/') ||
          slot == null ||
          slot < 0 ||
          delivery == null ||
          delivery.isUtc) {
        return null;
      }
      if (key[1] == 'primary' && key[4] == 'daily' && data['daily'] == true) {
        return MedicationReminderPayload._(
          uid,
          identity,
          medicationId,
          slot,
          delivery,
          null,
        );
      }
      if (key[1] != 'snooze' || data['daily'] != false) return null;
      final dose = DateTime.tryParse(key[4] as String);
      if (dose == null ||
          dose.isUtc ||
          dose.second != 0 ||
          dose.millisecond != 0 ||
          dose.microsecond != 0) {
        return null;
      }
      return MedicationReminderPayload._(
        uid,
        identity,
        medicationId,
        slot,
        delivery,
        dose,
      );
    } catch (_) {
      return null;
    }
  }

  DateTime? doseForDelivery(DateTime? posted) {
    if (posted == null || posted.isBefore(delivery)) return null;
    if (originalDose != null) return originalDose;
    final dose = DateTime(
      posted.year,
      posted.month,
      posted.day,
      delivery.hour,
      delivery.minute,
    );
    return posted.isBefore(dose) ? null : dose;
  }

  String snoozeIdentity(DateTime dose) => medicationEventKey(
    uid,
    'snooze',
    medicationId,
    '$slot',
    dose.toIso8601String(),
  );
}

String medicationDoseTime(DateTime time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

bool canSnoozeMedicationDose(DateTime dose, DateTime now) =>
    DoseStateEngine.determineDoseState(
      selectedDate: dose,
      reminderTime: medicationDoseTime(dose),
      status: AdherenceStatus.pending,
      now: now,
    ).canMarkTaken;
