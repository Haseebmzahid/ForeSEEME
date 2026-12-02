import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/widgets/medical_disclaimer.dart';
import '../../auth/presentation/auth_providers.dart';
import '../domain/repositories/disclaimer_repository.dart';
import 'disclaimer_providers.dart';

class DisclaimerAcceptanceScreen extends ConsumerStatefulWidget {
  const DisclaimerAcceptanceScreen({super.key});

  @override
  ConsumerState<DisclaimerAcceptanceScreen> createState() =>
      _DisclaimerAcceptanceScreenState();
}

class _DisclaimerAcceptanceScreenState
    extends ConsumerState<DisclaimerAcceptanceScreen> {
  bool _saving = false;
  Object? _writeError;

  Future<void> _accept() async {
    setState(() {
      _saving = true;
      _writeError = null;
    });
    try {
      await ref.read(acceptDisclaimerProvider)();
    } catch (error) {
      if (mounted) setState(() => _writeError = error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _message(Object error) {
    final code = error is FirebaseException ? error.code : '';
    if (error is TimeoutException || code == 'deadline-exceeded') {
      return 'The request timed out. Retry the check to see whether your acceptance was saved.';
    }
    if (error is DisclaimerSessionExpired ||
        [
          'unauthenticated',
          'user-disabled',
          'user-not-found',
          'user-token-expired',
          'invalid-user-token',
        ].contains(code)) {
      return 'Your session has ended. Sign in again to continue.';
    }
    if (code == 'permission-denied') {
      return 'Access to your acceptance record was denied. Try signing in again. If this continues, contact support.';
    }
    if (code == 'unavailable' || code == 'network-request-failed') {
      return 'The service is unreachable. Check your connection and retry.';
    }
    if (error is InvalidAcceptance) {
      return error.canReaccept
          ? 'Your earlier record is incomplete. Review the disclaimer and accept again to create a new confirmation.'
          : 'Your confirmation needs review. Contact support to recover access.';
    }
    return 'We couldn’t confirm acceptance. Retry the check.';
  }

  @override
  Widget build(BuildContext context) {
    final acceptance = ref.watch(disclaimerAcceptedProvider);
    final error = _writeError ?? acceptance.error;
    final checking = acceptance.isLoading;
    final renew =
        _writeError == null && error is InvalidAcceptance && error.canReaccept;
    final accepted = error == null && acceptance.value == true;
    final busy = _saving || checking || accepted;
    final label = _saving
        ? 'Saving acceptance…'
        : checking
        ? 'Checking acceptance…'
        : accepted
        ? 'Acceptance confirmed'
        : renew
        ? 'I accept again'
        : error != null
        ? 'Retry check'
        : 'I accept';
    return Scaffold(
      appBar: AppBar(title: const Text('Health disclaimer')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const MedicalDisclaimer.banner(),
            const SizedBox(height: 24),
            Semantics(
              liveRegion: true,
              child: Text(
                busy
                    ? label
                    : error != null
                    ? _message(error)
                    : 'Please review and accept the disclaimer to continue.',
              ),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : error == null || renew
                  ? _accept
                  : () {
                      setState(() => _writeError = null);
                      ref.invalidate(disclaimerAcceptedProvider);
                    },
              child: Text(busy ? 'Continue' : label),
            ),
            TextButton(
              onPressed: () =>
                  ref.read(authNotifierProvider.notifier).signOut(),
              child: const Text('Sign out'),
            ),
          ],
        ),
      ),
    );
  }
}
