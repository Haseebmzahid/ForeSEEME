/// Client-side access check for the operator-only admin surface.
abstract class AdminRepository {
  /// Reports whether the account has the Firebase admin claim and a second
  /// factor accepted by the server. The backend enforces access independently.
  Future<bool> isCurrentUserAdmin();
}
