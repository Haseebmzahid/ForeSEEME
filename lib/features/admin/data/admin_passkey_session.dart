import 'dart:async';

import 'package:flutter/foundation.dart';

/// Holds the application's opaque administrator session in process memory.
class AdminPasskeySession {
  AdminPasskeySession();

  static final instance = AdminPasskeySession();
  final changes = ValueNotifier<int>(0);
  String? _uid;
  String? _handle;
  Future<String>? _binding;
  DateTime? _expiresAt;
  Timer? _expiry;
  int _generation = 0;

  int get generation => _generation;
  String? handleFor(String uid) => uid == _uid ? _handle : null;
  bool expiredFor(String uid) =>
      _uid == uid && _expiresAt?.isAfter(DateTime.now()) == false;
  bool hasElevationFor(String uid) => _uid == uid && _expiresAt != null;

  Future<String> bind(String uid, Future<String> Function() request) async {
    observe(uid);
    if (_handle case final handle?) return handle;
    final generation = _generation;
    final operation = _binding ??= request();
    try {
      final issued = await operation;
      if (generation != _generation || uid != _uid) {
        throw StateError('Administrator session changed');
      }
      return _handle = issued;
    } finally {
      if (identical(_binding, operation)) _binding = null;
    }
  }

  void observe(String? uid) {
    if (_uid == uid) return;
    clear(notify: _uid != null);
    _uid = uid;
  }

  void confirm(String uid, int generation, int? expiresAt) {
    if (_generation != generation || _uid != uid || _handle == null) return;
    final expiry = expiresAt == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(expiresAt, isUtc: true);
    if (expiry == _expiresAt) return;
    _expiresAt = expiry;
    _expiry?.cancel();
    if (expiry != null && expiry.isAfter(DateTime.now())) {
      _expiry = Timer(expiry.difference(DateTime.now()), () => changes.value++);
    }
    changes.value++;
  }

  Future<void> clear({bool notify = true}) async {
    _generation++;
    _handle = null;
    _uid = null;
    _binding = null;
    _expiresAt = null;
    _expiry?.cancel();
    if (notify) changes.value++;
  }
}
