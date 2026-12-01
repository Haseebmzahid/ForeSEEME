import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../medication/data/services/medication_schedule_ledger.dart';
import '../../../medication/domain/services/dose_state_engine.dart';
import '../../../medication/domain/services/medication_notification_action.dart';

class PostedMedicationNotification {
  const PostedMedicationNotification({
    required this.id,
    required this.postedAt,
    required this.title,
    required this.body,
    this.payload,
    this.opened = false,
    this.android = false,
  });

  final int id;
  final DateTime postedAt;
  final String title;
  final String body;
  final String? payload;
  final bool opened;
  final bool android;
}

class LocalReminderEntry {
  const LocalReminderEntry({
    required this.id,
    required this.kind,
    required this.category,
    required this.title,
    required this.body,
    required this.timestamp,
    required this.read,
    this.doseKey,
  });

  final String id;
  final String kind;
  final String category;
  final String title;
  final String body;
  final DateTime timestamp;
  final bool read;
  final String? doseKey;
}

typedef LocalReminderHistory = ({
  List<LocalReminderEntry> entries,
  Map<String, DateTime> pendingSnoozes,
});

/// Device-local, UID-scoped history of observed notifications. The scheduling
/// registration binds Android's app-owned OS ID to its original account and
/// event. A registration alone never produces an inbox item.
class LocalReminderInbox {
  LocalReminderInbox(this._preferences);

  static final instance = LocalReminderInbox(SharedPreferences.getInstance);
  static const _registrationsKey = 'notification_inbox_registrations_v1';
  static const _historyPrefix = 'notification_inbox_history_v1_';
  static const _historyLimit = 100;
  static const _registryLimit = 512;
  static const _channel = MethodChannel('fyp_foreseeme/medication_delivery');
  final Future<SharedPreferences> Function() _preferences;
  final _changes = StreamController<void>.broadcast();
  Future<void> _tail = Future.value();

  Future<void> _write(Future<void> Function(SharedPreferences) action) {
    final next = _tail.then((_) async => action(await _preferences()));
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  static List<Map<String, dynamic>> _read(SharedPreferences prefs, String key) {
    try {
      return (jsonDecode(prefs.getString(key) ?? '[]') as List)
          .whereType<Map<String, dynamic>>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _save(
    SharedPreferences prefs,
    String key,
    List<Map<String, dynamic>> records,
  ) async {
    if (!await prefs.setString(key, jsonEncode(records))) {
      throw StateError('Notification inbox could not be saved');
    }
    _changes.add(null);
  }

  Future<void> register({
    required int id,
    required String payload,
    String? immediateIdentity,
    required DateTime startedAt,
  }) async {
    final Map<String, dynamic> envelope;
    if (immediateIdentity == null) {
      final value = jsonDecode(payload);
      if (value is! Map<String, dynamic> || value['owner'] != 'medication_v1') {
        return;
      }
      envelope = value;
    } else {
      envelope = {
        'identity': immediateIdentity,
        'category': payload,
        'daily': false,
      };
    }
    final key = envelope['identity'];
    final identity = key is String ? _identity(key) : null;
    if (id >= 0 ||
        identity == null ||
        (immediateIdentity == null && envelope['uid'] != identity.first)) {
      return;
    }
    final category = envelope['category'];
    if (category is! String) return;
    final due = immediateIdentity == null
        ? DateTime.tryParse(envelope['time'] as String? ?? '')
        : startedAt;
    if (due == null) return;
    final daily = envelope['daily'] == true;
    final start = startedAt.millisecondsSinceEpoch;
    await _write((prefs) async {
      final records = _read(prefs, _registrationsKey);
      final prior = records
          .where((r) => r['id'] == id && r['end'] == null)
          .lastOrNull;
      if (prior != null &&
          prior['identity'] == key &&
          prior['category'] == category &&
          (daily
              ? medicationDoseTime(DateTime.parse(prior['due'] as String)) ==
                    medicationDoseTime(due)
              : prior['due'] == due.toIso8601String())) {
        return;
      }
      if (prior != null) prior['end'] = start;
      records.add({
        'id': id,
        'identity': key,
        'category': category,
        'daily': daily,
        'start': start,
        'due': due.toIso8601String(),
      });
      // Keep active ownership bindings even when the device has many reminders.
      while (records.length > _registryLimit) {
        final old = startedAt.subtract(const Duration(days: 30));
        final index = records.indexWhere(
          (r) =>
              r['end'] != null ||
              (r['daily'] != true &&
                  DateTime.parse(r['due'] as String).isBefore(old)),
        );
        if (index < 0) break;
        records.removeAt(index);
      }
      await _save(prefs, _registrationsKey, records);
    });
  }

  Future<void> cancel(int id, DateTime at) => _write((prefs) async {
    final records = _read(prefs, _registrationsKey);
    final prior = records
        .where((r) => r['id'] == id && r['end'] == null)
        .lastOrNull;
    if (prior == null) return;
    prior['end'] = at.millisecondsSinceEpoch;
    await _save(prefs, _registrationsKey, records);
  });

  static List<String>? _identity(String key) {
    try {
      final list = jsonDecode(key);
      if (list is! List ||
          list.length != 5 ||
          list.any((part) => part is! String)) {
        return null;
      }
      final values = list.cast<String>();
      return values.first.isEmpty ? null : values;
    } catch (_) {
      return null;
    }
  }

  Future<void> capture(String uid, {required bool Function() current}) async {
    try {
      final records = await _channel.invokeListMethod<Map<Object?, Object?>>(
        'deliveredNotifications',
      );
      if (records == null || records.isEmpty || !current()) return;
      await record(uid, [
        for (final record in records)
          if (record['id'] case final int id)
            if (record['postedAt'] case final int millis)
              if (record['title'] case final String title)
                PostedMedicationNotification(
                  id: id,
                  postedAt: DateTime.fromMillisecondsSinceEpoch(millis),
                  title: title,
                  body: record['body'] as String? ?? '',
                  payload: record['payload'] as String?,
                  opened: record['opened'] == true,
                  android: record['android'] == true,
                ),
      ], current: current);
    } on MissingPluginException {
      // This mobile delivery API has no desktop or web implementation.
    }
  }

  Future<void> record(
    String uid,
    List<PostedMedicationNotification> deliveries, {
    required bool Function() current,
  }) => _write((prefs) async {
    if (!current() || deliveries.isEmpty) return;
    final registrations = _read(prefs, _registrationsKey);
    final activeAlarms = _activeAlarms(prefs);
    final key = '$_historyPrefix$uid';
    final history = _read(prefs, key);
    final known = {for (final row in history) row['id']: row};
    final oldestKept = history.length >= _historyLimit
        ? history.last['posted'] as int
        : null;
    var changed = false;
    for (final item in deliveries) {
      final posted = item.postedAt.millisecondsSinceEpoch;
      final binding = registrations.reversed
          .where(
            (r) =>
                r['id'] == item.id &&
                posted >= (r['start'] as int) &&
                (r['end'] == null || posted < (r['end'] as int)),
          )
          .firstOrNull;
      if (binding == null) continue;
      final identityKey = binding['identity'] as String;
      final identity = _identity(identityKey);
      if (identity == null || identity[0] != uid) continue;
      if (item.android && item.id >= -0x40000000) {
        // Android does not expose the payload of a passive delivery. Verify
        // the ID against the scheduler's current owner as well as history.
        // An interrupted inbox write cannot reattribute a reused OS ID.
        final alarm = activeAlarms[identityKey];
        if (alarm is! Map || alarm['id'] != item.id || alarm['uid'] != uid) {
          continue;
        }
      }
      // Darwin supplies an independent copy of the scheduled payload. If it
      // has an ownership envelope it must agree with the local registration.
      if (item.payload?.startsWith('{') == true) {
        try {
          final value = jsonDecode(item.payload!);
          if (value is! Map ||
              value['owner'] != 'medication_v1' ||
              value['identity'] != identityKey ||
              value['uid'] != uid) {
            continue;
          }
        } on FormatException {
          continue;
        }
      }
      final due = DateTime.parse(binding['due'] as String);
      if (item.postedAt.isBefore(due)) continue;
      final kind = identity[1];
      final day = DoseStateEngine.dateOnly(item.postedAt);
      final occurrence = binding['daily'] == true ? day : due;
      final id = jsonEncode([identityKey, occurrence.toIso8601String()]);
      final existing = known[id];
      if (existing != null) {
        if (item.opened && existing['read'] != true) {
          existing['read'] = true;
          changed = true;
        }
        continue;
      }
      if (oldestKept != null && posted < oldestKept) continue;
      final dose = switch (kind) {
        'primary' => DoseStateEngine.scheduledDateTime(
          day,
          medicationDoseTime(due),
        ),
        'snooze' => DateTime.tryParse(identity[4]),
        _ => null,
      };
      final entry = <String, dynamic>{
        'id': id,
        'kind': kind,
        'category': binding['category'],
        'title': item.title,
        'body': item.body,
        'posted': posted,
        'read': item.opened,
        if (dose != null) 'doseKey': _doseKey(identity, dose),
      };
      history.add(entry);
      known[id] = entry;
      changed = true;
    }
    if (!changed || !current()) return;
    history.sort((a, b) => (b['posted'] as int).compareTo(a['posted'] as int));
    await _save(prefs, key, history.take(_historyLimit).toList());
  });

  static String _doseKey(List<String> identity, DateTime dose) => jsonEncode([
    identity[2],
    DoseStateEngine.dateOnly(dose).toIso8601String(),
    medicationDoseTime(dose),
  ]);

  Stream<LocalReminderHistory> watch(String uid) async* {
    final prefs = await _preferences();
    // The subscription is attached before the first snapshot.
    yield* Stream.multi((controller) {
      void emit() {
        final entries = _read(prefs, '$_historyPrefix$uid')
            .map(
              (row) => LocalReminderEntry(
                id: row['id'] as String,
                kind: row['kind'] as String,
                category: row['category'] as String,
                title: row['title'] as String,
                body: row['body'] as String,
                timestamp: DateTime.fromMillisecondsSinceEpoch(
                  row['posted'] as int,
                ),
                read: row['read'] == true,
                doseKey: row['doseKey'] as String?,
              ),
            )
            .toList();
        final pending = <String, DateTime>{};
        for (final row in _read(prefs, _registrationsKey)) {
          if (row['end'] != null) continue;
          final identity = _identity(row['identity'] as String);
          if (identity == null ||
              identity[0] != uid ||
              identity[1] != 'snooze') {
            continue;
          }
          final dose = DateTime.tryParse(identity[4]);
          final delivery = DateTime.tryParse(row['due'] as String);
          if (dose != null && delivery != null) {
            pending[_doseKey(identity, dose)] = delivery;
          }
        }
        controller.add((entries: entries, pendingSnoozes: pending));
      }

      final subscription = _changes.stream.listen((_) => emit());
      controller.onCancel = subscription.cancel;
      emit();
    });
  }

  Future<void> markRead(
    String uid, {
    String? id,
    required bool Function() current,
  }) => _write((prefs) async {
    if (!current()) return;
    final key = '$_historyPrefix$uid';
    final history = _read(prefs, key);
    var changed = false;
    for (final row in history) {
      if (row['read'] != true && (id == null || id == row['id'])) {
        row['read'] = true;
        changed = true;
      }
    }
    if (changed && current()) await _save(prefs, key, history);
  });

  static Map<String, dynamic> _activeAlarms(SharedPreferences prefs) {
    try {
      return jsonDecode(
            prefs.getString(MedicationScheduleLedger.storageKey) ?? '{}',
          )
          as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }
}
