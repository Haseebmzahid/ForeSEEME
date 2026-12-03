import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyp_foreseeme/features/admin/data/admin_passkey_session.dart';

void main() {
  test('normal refresh retains the handle and elevation', () async {
    final session = AdminPasskeySession();
    addTearDown(session.clear);
    expect(await session.bind('operator', () async => 'first'), 'first');
    session.confirm(
      'operator',
      session.generation,
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
    );
    session.observe('operator');
    expect(await session.bind('operator', () async => 'unexpected'), 'first');
    expect(session.hasElevationFor('operator'), isTrue);
  });

  test('same-UID sign-in needs a fresh handle and assertion', () async {
    final session = AdminPasskeySession();
    addTearDown(session.clear);
    await session.bind('operator', () async => 'first');
    final previous = session.generation;
    await session.clear();
    expect(await session.bind('operator', () async => 'second'), 'second');
    session.confirm(
      'operator',
      previous,
      DateTime.now().millisecondsSinceEpoch,
    );
    expect(session.hasElevationFor('operator'), isFalse);
    expect(AdminPasskeySession().handleFor('operator'), isNull);
  });

  test('account switch discards a pending bind response', () async {
    final session = AdminPasskeySession();
    addTearDown(session.clear);
    final response = Completer<String>();
    final pending = session.bind('first', () => response.future);
    final denied = expectLater(pending, throwsStateError);
    await session.bind('second', () async => 'new');
    response.complete('old');
    await denied;
    expect(session.handleFor('first'), isNull);
    expect(session.handleFor('second'), 'new');
  });
}
