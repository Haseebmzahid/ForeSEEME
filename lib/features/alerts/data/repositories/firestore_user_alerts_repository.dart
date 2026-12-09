import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../../domain/models/user_alert.dart';
import '../../domain/repositories/user_alerts_repository.dart';

/// Firestore implementation of [UserAlertsRepository].
///
/// Reads the owner's `userAlerts/{uid}/items` subcollection and marks single
/// alerts read. The subcollection is populated exclusively by the backend
/// dispatch engine via the Admin SDK (`docs/alert_dispatch_design.md`); the app
/// never creates or deletes entries — the Firestore rules enforce this.
class FirestoreUserAlertsRepository implements UserAlertsRepository {
  final FirebaseFirestore _firestore;

  FirestoreUserAlertsRepository({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance;

  /// Inbox display window (Sprint 6A, S6A-08): a deliberate scale decision,
  /// not backend pagination. At FYP scale a user accumulates at most a
  /// handful of risk alerts a week, so 50 is generously beyond what anyone
  /// will realistically have unread/recent at once. If the inbox ever needs
  /// to show more, the fix is cursor-based pagination on this same query —
  /// not raising this constant indefinitely.
  static const int _inboxWindowSize = 50;

  // Mirrors the operator publisher's narrow navigation contract.
  static const _systemUpdateRoutes = {'/home', '/resources', '/risk-map'};

  bool _validInboxItem(Map<String, dynamic> data, {required bool fromCache}) {
    if (data['category'] != 'system_update') return true;
    final title = data['title'];
    final body = data['body'];
    return !fromCache &&
        title is String &&
        title.trim().isNotEmpty &&
        title.length <= 120 &&
        body is String &&
        body.trim().isNotEmpty &&
        body.length <= 1000 &&
        data['createdAt'] is Timestamp &&
        data['read'] is bool &&
        _systemUpdateRoutes.contains(data['deepLink']);
  }

  /// Per-user inbox items live at `userAlerts/{uid}/items`.
  CollectionReference<Map<String, dynamic>> _itemsRef(String uid) =>
      _firestore.collection('userAlerts').doc(uid).collection('items');

  @override
  Future<UserAlertModel?> getAlertForPush(String uid, String pushId) async {
    final snapshot = await _itemsRef(uid)
        .where('pushId', isEqualTo: pushId)
        .limit(1)
        .get(const GetOptions(source: Source.server));
    final doc = snapshot.docs.firstOrNull;
    return doc == null ? null : _parse(doc, fromCache: false);
  }

  @override
  Future<UserAlertModel?> getAlert(String uid, String alertId) async {
    final doc = await _itemsRef(
      uid,
    ).doc(alertId).get(const GetOptions(source: Source.server));
    return _parse(doc, fromCache: false);
  }

  @override
  Future<List<UserAlertModel>> fetchRecentAlerts(String uid) async {
    final snapshot = await _recent(
      uid,
    ).get(const GetOptions(source: Source.server));
    return _parseSnapshot(snapshot);
  }

  @override
  Stream<List<UserAlertModel>> watchAlerts(
    String uid, {
    bool serverOnly = false,
  }) => _recent(uid)
      .snapshots(includeMetadataChanges: true)
      .where((snapshot) => !serverOnly || !snapshot.metadata.isFromCache)
      .map(_parseSnapshot);

  Query<Map<String, dynamic>> _recent(String uid) {
    // Newest first: `createdAt` is a server Timestamp set by the engine, so it
    // sorts chronologically. A real-time snapshot keeps the inbox and its unread
    // badge live without a manual refresh. Capped at `_inboxWindowSize` — see
    // its doc comment; `markAllRead` below intentionally has no such cap since
    // it must act on every unread doc, not just the displayed window.
    return _itemsRef(
      uid,
    ).orderBy('createdAt', descending: true).limit(_inboxWindowSize);
  }

  List<UserAlertModel> _parseSnapshot(
    QuerySnapshot<Map<String, dynamic>> snapshot,
  ) => [
    for (final doc in snapshot.docs)
      ?_parse(doc, fromCache: snapshot.metadata.isFromCache),
  ];

  UserAlertModel? _parse(
    DocumentSnapshot<Map<String, dynamic>> doc, {
    required bool fromCache,
  }) {
    final data = doc.data();
    if (data == null || !_validInboxItem(data, fromCache: fromCache)) {
      return null;
    }
    try {
      return UserAlertModel.fromJson(doc.id, data);
    } on TypeError {
      debugPrint('Skipping an alert with invalid Firestore field types.');
      return null;
    }
  }

  @override
  Future<void> markRead(String uid, String alertId) async {
    // Only `read`/`readAt` may change (owner mark-read rule §6). `readAt` uses a
    // server timestamp so it matches the engine's write convention.
    final item = _itemsRef(uid).doc(alertId);
    try {
      await item.update({'read': true, 'readAt': FieldValue.serverTimestamp()});
    } on FirebaseException catch (error) {
      if (alertId.startsWith('system-update:') &&
          (error.code == 'permission-denied' || error.code == 'not-found') &&
          !(await item.get(const GetOptions(source: Source.server))).exists) {
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> markAllRead(String uid) async {
    // Use the owner rule for every unread item, with bounded concurrency.
    final unread = await _itemsRef(uid).where('read', isEqualTo: false).get();
    if (unread.docs.isEmpty) return;

    // Independent writes also allow an announcement withdrawn after this
    // query to disappear without blocking the other read receipts.
    for (var offset = 0; offset < unread.docs.length; offset += 25) {
      await Future.wait(
        unread.docs.skip(offset).take(25).map((doc) => markRead(uid, doc.id)),
      );
    }
  }
}
