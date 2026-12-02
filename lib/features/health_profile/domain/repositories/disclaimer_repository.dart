/// Increment when the accepted wording changes, and deploy its rules first.
const currentDisclaimerVersion = 'v1';
const disclaimerTimeout = Duration(seconds: 15);

class InvalidAcceptance implements Exception {
  const InvalidAcceptance(this.reason, {this.canReaccept = true});
  final String reason;
  final bool canReaccept;
}

class DisclaimerSessionExpired implements Exception {
  const DisclaimerSessionExpired();
}

abstract interface class DisclaimerRepository {
  Future<bool> hasAccepted(String uid, String version);
  Future<void> accept(String uid, String version);
}
