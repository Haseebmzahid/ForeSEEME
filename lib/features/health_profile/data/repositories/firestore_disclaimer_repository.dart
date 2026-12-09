import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../../domain/repositories/disclaimer_repository.dart';

// Persist the signed-in user's acceptance and expose the evidence consumed by the onboarding route guard.
class FirestoreDisclaimerRepository implements DisclaimerRepository {
  FirestoreDisclaimerRepository({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance {
    if (kDebugMode && firestore == null) {
      debugPrint(
        'Disclaimer Firestore project=${_firestore.app.options.projectId}',
      );
    }
  }

  final FirebaseFirestore _firestore;

  DocumentReference<Map<String, dynamic>> _record(String uid, String version) =>
      _firestore.doc('medicalDisclaimerAcceptances/$uid/versions/$version');

  String? _problem(
    DocumentSnapshot<Map<String, dynamic>> record,
    String version,
  ) {
    final data = record.data();
    if (data == null) return 'missing-document';
    if (data['version'] != version) return 'version-mismatch';
    if (!data.containsKey('acceptedAt')) return 'missing-timestamp';
    if (data['acceptedAt'] is! Timestamp) return 'invalid-timestamp-type';
    return null;
  }

  void _inspect(DocumentSnapshot<Map<String, dynamic>> record, String version) {
    if (kDebugMode) {
      debugPrint(
        'Disclaimer snapshot path=${record.reference.path} exists=${record.exists} '
        'pending=${record.metadata.hasPendingWrites} validation=${_problem(record, version) ?? "valid"}',
      );
    }
    if (record.metadata.hasPendingWrites || record.metadata.isFromCache) {
      throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
    }
  }

  @override
  Future<bool> hasAccepted(String uid, String version) async {
    const server = GetOptions(source: Source.server);
    final ref = _record(uid, version);
    final record = await ref.get(server);
    _inspect(record, version);
    if (!record.exists) return false;
    final problem = _problem(record, version);
    if (problem == null) return true;
    final renewal = await ref
        .collection('reacceptances')
        .doc('confirmation')
        .get(server);
    _inspect(renewal, version);
    if (!renewal.exists) throw InvalidAcceptance(problem);
    final renewalProblem = _problem(renewal, version);
    if (renewalProblem != null) {
      throw InvalidAcceptance(renewalProblem, canReaccept: false);
    }
    return true;
  }

  @override
  Future<void> accept(String uid, String version) async {
    final record = _record(uid, version);
    await _firestore.runTransaction<void>((transaction) async {
      final existing = await transaction.get(record);
      _inspect(existing, version);
      var target = record;
      if (existing.exists) {
        if (_problem(existing, version) == null) return;
        target = record.collection('reacceptances').doc('confirmation');
        final renewal = await transaction.get(target);
        _inspect(renewal, version);
        if (renewal.exists) {
          final problem = _problem(renewal, version);
          if (problem != null) {
            throw InvalidAcceptance(problem, canReaccept: false);
          }
          return;
        }
      }
      transaction.set(target, {
        'version': version,
        'acceptedAt': FieldValue.serverTimestamp(),
      });
    }, timeout: disclaimerTimeout);
  }
}
