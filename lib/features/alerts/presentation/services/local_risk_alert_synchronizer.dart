import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/incoming_alert.dart';
import '../../domain/models/user_alert.dart';
import '../../domain/repositories/user_alerts_repository.dart';
import '../../domain/services/alert_presenter.dart';

/// Presents recent, unread Firestore risk alerts once per account on this device.
class LocalRiskAlertSynchronizer {
  LocalRiskAlertSynchronizer({
    required UserAlertsRepository repository,
    required AlertPresenter presenter,
    required SharedPreferences preferences,
    required String? Function() currentUid,
    required Future<bool> Function() canPost,
    required Future<void> Function(int id) cancel,
    DateTime Function()? clock,
  }) : _repository = repository,
       _presenter = presenter,
       _preferences = preferences,
       _currentUid = currentUid,
       _canPost = canPost,
       _cancel = cancel,
       _clock = clock ?? DateTime.now;

  static const _ledgerPrefix = 'risk_notification_v1:';
  static const _catchUpWindow = Duration(hours: 24);

  final UserAlertsRepository _repository;
  final AlertPresenter _presenter;
  final SharedPreferences _preferences;
  final String? Function() _currentUid;
  final Future<bool> Function() _canPost;
  final Future<void> Function(int id) _cancel;
  final DateTime Function() _clock;
  final Map<String, int> _unpersisted = {};

  StreamSubscription<List<UserAlertModel>>? _subscription;
  Future<void> _pending = Future.value();
  String? _uid;
  bool _sessionKnown = false;
  bool _active = false;
  bool _disposed = false;
  int _generation = 0;

  void setSession(String? uid) {
    if (_sessionKnown && _uid == uid) {
      _listen();
      return;
    }
    _sessionKnown = true;
    _uid = uid;
    _stopListening();
    _queue(() => _dismissOtherAccounts(_uid));
    _listen();
  }

  void setActive(bool active) {
    if (_active == active) return;
    _active = active;
    if (active) {
      _listen();
      unawaited(refresh());
    } else {
      _stopListening();
    }
  }

  Future<void> refresh() async {
    final uid = _uid;
    final generation = _generation;
    if (uid == null || !_isCurrent(uid, generation)) return;
    try {
      final alerts = await _repository.fetchRecentAlerts(uid);
      await _queue(() => _present(uid, generation, alerts));
    } catch (error) {
      _log('fetch', error);
    }
  }

  /// Resolve the authoritative item for both risk transports. Only an
  /// untyped push resolved to a weekly report gets the legacy fallback.
  Future<bool> handlePush(IncomingAlert message) async {
    final uid = message.data['recipientUid'];
    final generation = _generation;
    if (uid == null || !_isCurrent(uid, generation)) return true;

    final pushId = message.data['alertId'];
    if (pushId == null || pushId.isEmpty || pushId.contains('/')) {
      debugPrint('Alert push has no valid inbox reference.');
      return true;
    }
    try {
      final alert = await _repository
          .getAlertForPush(uid, pushId)
          .timeout(const Duration(seconds: 5));
      if (!_isCurrent(uid, generation)) return true;
      if (alert != null && alert.isRiskAlert) {
        await _queue(() => _present(uid, generation, [alert]));
      } else if (!message.isRiskPush &&
          message.notificationType == null &&
          alert?.category == IncomingAlert.weeklyReportType) {
        return false;
      } else {
        debugPrint('Alert push did not resolve to a supported Firestore item.');
      }
    } catch (error) {
      _log('push lookup', error);
    }
    return true;
  }

  void _listen() {
    final uid = _uid;
    final generation = _generation;
    if (_subscription != null || uid == null || !_isCurrent(uid, generation)) {
      return;
    }
    _subscription = _repository
        .watchAlerts(uid, serverOnly: true)
        .listen(
          (alerts) => _queue(() => _present(uid, generation, alerts)),
          onError: (Object error) => _log('listener', error),
          onDone: () {
            if (generation == _generation) _subscription = null;
          },
        );
  }

  void _stopListening() {
    _generation++;
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      unawaited(
        subscription.cancel().catchError((Object error) {
          _log('subscription cancellation', error);
        }),
      );
    }
  }

  bool _isCurrent(String uid, int generation) =>
      !_disposed &&
      _active &&
      generation == _generation &&
      uid == _uid &&
      uid == _currentUid();

  Future<void> _queue(Future<void> Function() action) {
    return _pending = _pending.then((_) => action()).catchError((Object error) {
      _log('synchronization', error);
    });
  }

  Future<void> _present(
    String uid,
    int generation,
    List<UserAlertModel> alerts,
  ) async {
    final earliest = _clock().subtract(_catchUpWindow);
    for (final alert in alerts.reversed) {
      if (!_isCurrent(uid, generation)) return;
      if (!alert.isRiskAlert ||
          alert.read ||
          alert.riskEstimateId.isEmpty ||
          alert.id.isEmpty ||
          alert.id.contains('/') ||
          alert.createdAt?.isAfter(earliest) != true ||
          alert.title.trim().isEmpty ||
          alert.body.trim().isEmpty) {
        continue;
      }
      final identity = jsonEncode([uid, alert.id]);
      final key = '$_ledgerPrefix$identity';
      final unpersistedId = _unpersisted[key];
      if (unpersistedId != null) {
        await _persist(key, unpersistedId);
        continue;
      }
      if (_preferences.containsKey(key)) continue;

      try {
        if (!await _canPost() || !_isCurrent(uid, generation)) return;
        final id = _notificationId(identity);
        await _presenter.showForegroundAlert(
          IncomingAlert(
            data: {
              'recipientUid': uid,
              'alertId': alert.id,
              'firestoreItem': '1',
            },
            title: alert.title,
            body: alert.body,
            notificationId: id,
          ),
        );
        _unpersisted[key] = id;
        try {
          if (uid != _currentUid()) await _cancel(id);
        } finally {
          await _persist(key, id);
        }
      } catch (error) {
        _log('presentation', error);
      }
    }
  }

  Future<void> _persist(String key, int id) async {
    try {
      if (!await _preferences.setInt(key, id)) {
        throw StateError('Preference write failed');
      }
      _unpersisted.remove(key);
    } catch (error) {
      _log('ledger write', error);
    }
  }

  Future<void> _dismissOtherAccounts(String? uid) async {
    final ownerPrefix = '$_ledgerPrefix[${jsonEncode(uid)},';
    final keys = {..._preferences.getKeys(), ..._unpersisted.keys};
    for (final key in keys) {
      if (!key.startsWith(_ledgerPrefix) || key.startsWith(ownerPrefix)) {
        continue;
      }
      final id = _unpersisted[key] ?? _preferences.getInt(key);
      if (id == null) continue;
      try {
        await _cancel(id);
      } catch (error) {
        _log('notification cancellation', error);
      }
    }
  }

  static int _notificationId(String identity) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(identity)) {
      hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
    }
    return hash & 0x7fffffff;
  }

  static void _log(String operation, Object error) {
    debugPrint('Risk alert $operation failed (${error.runtimeType}).');
  }

  void dispose() {
    _disposed = true;
    _stopListening();
  }
}
