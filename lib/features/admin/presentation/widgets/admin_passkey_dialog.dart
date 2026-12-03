import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:fyp_foreseeme/features/auth/presentation/auth_providers.dart';

import '../../data/admin_passkey_session.dart';
import '../../data/repositories/admin_api_client.dart';
import '../../data/repositories/firebase_admin_repository.dart';
import '../admin_providers.dart';

Future<void> showAdminPasskeys(BuildContext context) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => const AdminPasskeyDialog(),
);

class AdminPasskeyDialog extends ConsumerStatefulWidget {
  const AdminPasskeyDialog({super.key});

  @override
  ConsumerState<AdminPasskeyDialog> createState() => _AdminPasskeyDialogState();
}

class _AdminPasskeyDialogState extends ConsumerState<AdminPasskeyDialog> {
  static const _channel = MethodChannel('fyp_foreseeme/admin_passkeys');
  final _enrollmentCode = TextEditingController();
  AdminSessionStatus? _status;
  List<Map<String, dynamic>> _credentials = [];
  bool _busy = false;
  bool _freshPrimaryRequired = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _supported) _run(_load);
    });
  }

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  AdminApiClient get _api => ref.read(adminApiClientProvider);
  bool get _hasGoogleSignIn =>
      FirebaseAuth.instance.currentUser?.providerData.any(
        (provider) => provider.providerId == 'google.com',
      ) ??
      false;

  @override
  void dispose() {
    _enrollmentCode.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final repository = ref.read(adminRepositoryProvider);
    final status = await repository.sessionStatus();
    if (!mounted) return;
    _status = status;
    if (status == AdminSessionStatus.elevated) {
      final data = await _api.request(['passkeys', 'list']);
      if (mounted) {
        _credentials = (data['credentials'] as List)
            .cast<Map<String, dynamic>>();
      }
    }
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool renewingSignIn = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
      if (!renewingSignIn) _freshPrimaryRequired = false;
    });
    try {
      await action();
    } on PlatformException catch (error) {
      _message = switch (error.code) {
        'cancelled' when renewingSignIn => 'Google verification cancelled.',
        'cancelled' => 'Passkey prompt cancelled.',
        'unsupported' =>
          'Passkeys require Android 9 or later and a compatible credential provider.',
        'no_credential' =>
          'No passkey was found. Try your backup device or credential provider.',
        'provider_unavailable' =>
          'Android found no available passkey provider. Check which password manager is enabled in Android settings.',
        'rp_validation_failed' =>
          'Android could not verify the link between ForeSeeMe and its passkey domain. Contact the service operator.',
        'create_failed' => 'Android returned without creating the passkey.',
        _ =>
          'Android could not complete the passkey prompt. Check your screen lock and credential provider, then retry.',
      };
      if (error.details case final String reference
          when kDebugMode &&
              !renewingSignIn &&
              const {
                'cancelled',
                'provider_unavailable',
                'create_failed',
                'rp_validation_failed',
              }.contains(error.code)) {
        _message = '$_message Android error: $reference.';
      }
    } on AdminApiException catch (error) {
      _message = error.toString();
      _freshPrimaryRequired = error.code == 'recent_primary_required';
      if (const {
        'admin_session_required',
        'invalid_session',
        'recent_sign_in_required',
        'mfa_required',
      }.contains(error.code)) {
        _status = AdminSessionStatus.expired;
        await AdminPasskeySession.instance.clear();
      }
    } on Object {
      _message = 'The administrator session could not be verified. Try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _ceremony({required bool register, bool backup = false}) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) throw const AdminApiException('invalid_session');
    final session = AdminPasskeySession.instance;
    await _api.bind(FirebaseAuth.instance.currentUser!);
    final generation = session.generation;
    final route = ['passkeys', register ? 'registration' : 'authentication'];
    final started = await _api.request(
      [...route, 'options'],
      payload: register
          ? {if (!backup) 'enrollmentCode': _enrollmentCode.text.trim()}
          : null,
    );
    if (!mounted ||
        generation != session.generation ||
        FirebaseAuth.instance.currentUser?.uid != uid) {
      return;
    }
    final response = await _channel.invokeMethod<String>(
      register ? 'create' : 'get',
      jsonEncode(started['options']),
    );
    if (response == null ||
        !mounted ||
        generation != session.generation ||
        FirebaseAuth.instance.currentUser?.uid != uid) {
      return;
    }
    final verified = await _api.request(
      [...route, 'verify'],
      payload: {
        'challengeId': started['challengeId'],
        'credential': jsonDecode(response),
      },
    );
    if (!mounted) return;
    if (register) {
      _enrollmentCode.clear();
      await _load();
      _message =
          'Passkey registered. ${backup ? 'Keep it available for recovery.' : 'Verify it to open administrator access.'}';
    } else {
      session.confirm(uid, generation, verified['expiresAt'] as int);
      if (!mounted) return;
      Navigator.of(context).pop();
    }
  }

  Future<void> _revoke(String id) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove this passkey?'),
        content: const Text(
          'Administrator sessions will end. You will need a remaining passkey to verify again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _api.request(['passkeys', 'revoke'], payload: {'credentialId': id});
    await AdminPasskeySession.instance.clear();
    _status = AdminSessionStatus.needsVerification;
    _message = 'Passkey removed. Verify with a remaining passkey.';
  }

  Future<void> _renewGoogleSignIn() async {
    final auth = FirebaseAuth.instance;
    final user = auth.currentUser;
    if (user == null) throw const AdminApiException('invalid_session');
    final account = await GoogleSignIn().signIn();
    if (account == null) {
      throw PlatformException(code: 'cancelled');
    }
    final google = await account.authentication;
    if (!mounted || auth.currentUser?.uid != user.uid) return;
    final result = await user.reauthenticateWithCredential(
      GoogleAuthProvider.credential(
        accessToken: google.accessToken,
        idToken: google.idToken,
      ),
    );
    if (result.user?.uid != user.uid || auth.currentUser?.uid != user.uid) {
      throw const AdminApiException('invalid_session');
    }
    // A renewed primary sign-in has a new session binding. Clear only the
    // local handle so the backend can bind the fresh Firebase session.
    await user.getIdToken(true);
    if (!mounted || auth.currentUser?.uid != user.uid) return;
    await AdminPasskeySession.instance.clear();
    if (!mounted) return;
    await _load();
    _freshPrimaryRequired = false;
    _message = 'Sign-in verified. Continue creating your passkey.';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(isAdminProvider, (_, next) {
      final error = next.error;
      if (_status == AdminSessionStatus.elevated &&
          error is FirebaseAuthException &&
          error.code == 'passkey-expired') {
        setState(() => _status = AdminSessionStatus.expired);
      }
    });
    final elevated = _status == AdminSessionStatus.elevated;
    final enroll = _status == AdminSessionStatus.needsEnrollment;
    final verify =
        _status == AdminSessionStatus.needsVerification ||
        _status == AdminSessionStatus.expired;
    final renewWithGoogle = _freshPrimaryRequired && _hasGoogleSignIn;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('Administrator passkeys'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!_supported)
              const Text('Administrator passkeys are available on Android.'),
            if (enroll && _busy) const Text('Setting up your passkey…'),
            if (enroll) ...[
              const Text(
                'Request a one-time enrollment code from your service operator.',
              ),
              TextField(
                controller: _enrollmentCode,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: 'Enrollment code'),
              ),
            ],
            if (verify)
              const Text(
                'A passkey is enrolled. Verify it to open the Admin Panel.',
              ),
            if (verify || enroll || elevated)
              const Text(
                'Android may ask you to use your fingerprint, face, or screen lock.',
              ),
            if (_status == AdminSessionStatus.revoked ||
                _status == AdminSessionStatus.nonAdmin ||
                _status == AdminSessionStatus.notSignedIn ||
                _status == AdminSessionStatus.roleVerificationFailed)
              const Text(
                'Administrator access is unavailable. Contact your service operator.',
              ),
            if (elevated) ...[
              const Text(
                'Keep a backup in a separate credential provider or on a separate device.',
              ),
              for (final credential in _credentials)
                ListTile(
                  title: Text(
                    'Passkey ${credential['id'].toString().substring(0, 8)}',
                  ),
                  subtitle: Text(
                    MaterialLocalizations.of(context).formatShortDate(
                      DateTime.fromMillisecondsSinceEpoch(
                        (credential['createdAt'] as int) * 1000,
                      ),
                    ),
                  ),
                  trailing: IconButton(
                    tooltip: 'Remove passkey',
                    onPressed: _busy || _credentials.length < 2
                        ? null
                        : () => _run(() => _revoke(credential['id'] as String)),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ),
            ],
            if (_message case final message?) Text(message),
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: LinearProgressIndicator(),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
          if (_freshPrimaryRequired)
            TextButton(
              onPressed: _busy
                  ? null
                  : renewWithGoogle
                  ? () => _run(_renewGoogleSignIn, renewingSignIn: true)
                  : () {
                      final auth = ref.read(authNotifierProvider.notifier);
                      Navigator.of(context).pop();
                      auth.signOut();
                    },
              child: Text(renewWithGoogle ? 'Verify with Google' : 'Sign out'),
            ),
          if (_supported && _status == null)
            TextButton(
              onPressed: _busy ? null : () => _run(_load),
              child: const Text('Retry'),
            ),
          if (enroll || verify || elevated)
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _run(
                      () => _ceremony(
                        register: enroll || elevated,
                        backup: elevated,
                      ),
                    ),
              child: Text(
                elevated
                    ? 'Add backup passkey'
                    : enroll
                    ? 'Create passkey'
                    : 'Verify passkey',
              ),
            ),
        ],
      ),
    );
  }
}
