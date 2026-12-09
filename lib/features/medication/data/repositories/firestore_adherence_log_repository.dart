import 'package:cloud_firestore/cloud_firestore.dart';
import '../../domain/repositories/adherence_log_repository.dart';
import '../../domain/models/adherence_log_model.dart';
import '../../domain/enums/medication_enums.dart';
import '../../domain/models/medication_model.dart';
import '../../domain/services/dose_state_engine.dart';
import '../../domain/services/medication_notification_action.dart';

enum ReminderDoseResult {
  taken,
  alreadyTaken,
  pending,
  unavailable,
  expired,
  accountChanged,
}

/// Firestore implementation of [AdherenceLogRepository].
// Persist dose outcomes and expose history to the check-in and analytics providers. Notification actions use the reminder-specific write path.
class FirestoreAdherenceLogRepository implements AdherenceLogRepository {
  final FirebaseFirestore _firestore;

  FirestoreAdherenceLogRepository({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance;

  CollectionReference<Map<String, dynamic>> _logsRef(String uid) =>
      _firestore.collection('users').doc(uid).collection('adherence_logs');

  /// Internal helper to format a [DateTime] to "yyyy-MM-dd"
  String _dateOnlyString(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  @override
  Future<void> logDose(AdherenceLogModel log) async {
    final docRef = log.id.isNotEmpty
        ? _logsRef(log.uid).doc(log.id)
        : _logsRef(log.uid).doc();

    await _firestore.runTransaction((transaction) async {
      final prior = await transaction.get(docRef);
      if (_finalStatus(prior.data(), log.status)) return;
      transaction.set(docRef, log.toJson());
    });
  }

  // All deterministic writers use the same transaction precondition. A
  // concurrent automatic miss or Check-In write retries against the winner.
  bool _finalStatus(Map<String, dynamic>? prior, AdherenceStatus next) {
    final status = AdherenceStatusX.fromJson(prior?['status'] as String?);
    if (status == AdherenceStatus.pending) return false;
    if (status == next) return true;
    throw StateError('The dose already has a final status.');
  }

  /// Reads both documents through the authenticated Firestore client.
  /// Firestore enforces verified ownership and session revocation on both reads
  /// and on commit, including retries after a competing medication/log change.
  Future<ReminderDoseResult> resolveReminderDose({
    required MedicationReminderPayload reminder,
    required DateTime dose,
    required DateTime Function() clock,
    required bool Function() accountIsCurrent,
    required bool markTaken,
  }) {
    final uid = reminder.uid;
    final time = medicationDoseTime(dose);
    final medicationRef = _firestore
        .collection('users')
        .doc(uid)
        .collection('medications')
        .doc(reminder.medicationId);
    final id = AdherenceLogModel.doseId(reminder.medicationId, dose, time);
    final logRef = _logsRef(uid).doc(id);
    return _firestore.runTransaction((transaction) async {
      if (!accountIsCurrent()) return ReminderDoseResult.accountChanged;
      final metadata = (await transaction.get(medicationRef)).data();
      if (metadata == null) return ReminderDoseResult.unavailable;
      final medication = MedicationModel.fromJson(
        reminder.medicationId,
        metadata,
      );
      if (medication.uid != uid || !medication.isActive) {
        return ReminderDoseResult.unavailable;
      }
      if (reminder.slot >= medication.reminderTimes.length ||
          medication.reminderTimes[reminder.slot] != time ||
          dose.isBefore(DoseStateEngine.dateOnly(medication.createdAt))) {
        return ReminderDoseResult.expired;
      }
      final prior = (await transaction.get(logRef)).data();
      if (!accountIsCurrent()) return ReminderDoseResult.accountChanged;
      final log = prior == null ? null : AdherenceLogModel.fromJson(id, prior);
      if (log?.status == AdherenceStatus.taken) {
        return ReminderDoseResult.alreadyTaken;
      }
      final state = DoseStateEngine.determineDoseState(
        selectedDate: dose,
        reminderTime: time,
        status: log?.status ?? AdherenceStatus.pending,
        confirmedAt: log?.confirmedAt,
        now: clock(),
      );
      if (!state.canMarkTaken) return ReminderDoseResult.expired;
      if (!markTaken) return ReminderDoseResult.pending;
      final date = DoseStateEngine.dateOnly(dose);
      final taken = AdherenceLogModel(
        id: id,
        medicationId: medication.id,
        uid: uid,
        scheduledTime: time,
        date: date,
        selectedDate: date,
        status: AdherenceStatus.taken,
      );
      transaction.set(logRef, {
        ...taken.toJson(),
        'confirmedAt': FieldValue.serverTimestamp(),
        'timestamp': FieldValue.serverTimestamp(),
      });
      return ReminderDoseResult.taken;
    });
  }

  @override
  Stream<List<AdherenceLogModel>> getLogsForDate(String uid, DateTime date) {
    final dateString = _dateOnlyString(date);

    // Queries Firestore where date string matches exactly
    return _logsRef(uid).where('date', isEqualTo: dateString).snapshots().map((
      snapshot,
    ) {
      return snapshot.docs.map((doc) {
        return AdherenceLogModel.fromJson(doc.id, doc.data());
      }).toList();
    });
  }

  @override
  Stream<List<AdherenceLogModel>> getLogsForDateRange(
    String uid,
    DateTime startDate,
    DateTime endDate,
  ) {
    final startString = _dateOnlyString(startDate);
    final endString = _dateOnlyString(endDate);

    return _logsRef(uid)
        .where('date', isGreaterThanOrEqualTo: startString)
        .where('date', isLessThanOrEqualTo: endString)
        .snapshots()
        .map((snapshot) {
          return snapshot.docs.map((doc) {
            return AdherenceLogModel.fromJson(doc.id, doc.data());
          }).toList();
        });
  }

  @override
  Future<void> updateLogStatus(
    String uid,
    String logId,
    AdherenceStatus status,
  ) async {
    final updates = <String, dynamic>{
      'status': status.toJson(),
      'confirmedAt': status != AdherenceStatus.pending
          ? FieldValue.serverTimestamp() // Log the exact time when confirmed
          : null,
      'timestamp': FieldValue.serverTimestamp(),
    };

    final ref = _logsRef(uid).doc(logId);
    await _firestore.runTransaction((transaction) async {
      final prior = await transaction.get(ref);
      if (_finalStatus(prior.data(), status)) return;
      transaction.update(ref, updates);
    });
  }
}
