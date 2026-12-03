"""Grant or revoke the ``admin`` custom claim for a Firebase Auth user (Sprint 5, Prompt 13).

The manual risk-override safety valve is gated on an ``admin`` custom claim, both
in `firestore.rules` (``request.auth.token.admin == true``) and in the app's
guarded admin surface. Custom claims can ONLY be set by the Admin SDK (never by a
client), so this small operator script is the trusted way to designate an operator.

Safety / configuration (GOLDEN_RULES #7 — no secrets in source):
- Service-account credentials path is read from ``GOOGLE_APPLICATION_CREDENTIALS``
  (the JSON is git-ignored, never committed).
- Against the Auth emulator, set ``FIREBASE_AUTH_EMULATOR_HOST`` instead; the
  project id comes from ``FIREBASE_PROJECT_ID`` / ``GCLOUD_PROJECT``.

The user must obtain a fresh Firebase ID token for a changed claim to take
effect. ForeSeeMe also requires backend passkey verification.

Run:
    # grant (by uid or email):
    GOOGLE_APPLICATION_CREDENTIALS=/path/sa.json python backend/scripts/set_admin_claim.py operator@example.com
    # revoke:
    GOOGLE_APPLICATION_CREDENTIALS=/path/sa.json python backend/scripts/set_admin_claim.py operator@example.com --revoke

See backend/scripts/README.md for the full, safe procedure.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import sys
import time
from pathlib import Path

import firebase_admin
from firebase_admin import auth, credentials, exceptions, firestore

logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
logger = logging.getLogger("set_admin_claim")

RECOVERY_PROJECT = "foreseeme-83587"


class RecoveryError(ValueError):
    """A diagnostic that is safe to print to the operator."""


def _init_app() -> None:
    if firebase_admin._apps:
        return
    cred_path = os.getenv("GOOGLE_APPLICATION_CREDENTIALS")
    emulator = os.getenv("FIREBASE_AUTH_EMULATOR_HOST")
    if cred_path:
        firebase_admin.initialize_app(credentials.Certificate(cred_path))
    elif emulator:
        project_id = (
            os.getenv("FIREBASE_PROJECT_ID")
            or os.getenv("GCLOUD_PROJECT")
            or "demo-foreseeme"
        )
        firebase_admin.initialize_app(options={"projectId": project_id})
    else:
        raise SystemExit(
            "Set GOOGLE_APPLICATION_CREDENTIALS (real project) or "
            "FIREBASE_AUTH_EMULATOR_HOST (emulator) before running this script."
        )


def _resolve_uid(identifier: str) -> str:
    """Accept either a uid or an email; return the uid."""
    if "@" in identifier:
        return auth.get_user_by_email(identifier).uid
    return auth.get_user(identifier).uid


def set_admin(identifier: str, *, grant: bool) -> None:
    auth_emulator = bool(os.getenv("FIREBASE_AUTH_EMULATOR_HOST"))
    firestore_emulator = bool(os.getenv("FIRESTORE_EMULATOR_HOST"))
    if not grant and auth_emulator != firestore_emulator:
        raise SystemExit("Revocation requires matching Auth and Firestore environments.")
    _init_app()
    if not grant and auth_emulator and firebase_admin.get_app().project_id != "demo-foreseeme":
        raise SystemExit("Emulator revocation requires demo-foreseeme.")
    uid = _resolve_uid(identifier)
    user = auth.get_user(uid)
    claims = dict(user.custom_claims or {})
    if grant:
        claims["admin"] = True
    else:
        claims.pop("admin", None)
    if grant:
        auth.set_custom_user_claims(uid, claims)
    else:
        # Support running this script directly from the repository root.
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from app.session_revocation import record_revocation

        if firestore_emulator:
            from google.auth.credentials import AnonymousCredentials
            from google.cloud.firestore import Client

            db = Client(project="demo-foreseeme", credentials=AnonymousCredentials())
        else:
            db = firestore.client()
        record_revocation(db, uid, int(time.time()))
        auth.set_custom_user_claims(uid, claims)
        auth.revoke_refresh_tokens(uid)
        valid_after = auth.get_user(uid).tokens_valid_after_timestamp
        record_revocation(db, uid, max(int(time.time()), valid_after // 1000))
    action = "granted" if grant else "revoked"
    logger.info("Admin claim %s.", action)
    if grant:
        logger.info("The operator must sign in again with an enrolled factor.")
    else:
        logger.info("Refresh tokens revoked and Firestore session cutoff recorded.")


def _recovery_app(project: str):
    if project != RECOVERY_PROJECT:
        raise RecoveryError("Select the explicit ForeSeeMe recovery project.")
    if any(os.getenv(key) for key in (
        "GOOGLE_APPLICATION_CREDENTIALS",
        "FIREBASE_AUTH_EMULATOR_HOST",
        "FIRESTORE_EMULATOR_HOST",
    )):
        raise RecoveryError("ADC recovery requires local Google ADC and no emulator.")
    if any(os.getenv(key) not in (None, project) for key in (
        "FIREBASE_PROJECT_ID", "GCLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT",
        "GOOGLE_CLOUD_QUOTA_PROJECT",
    )):
        raise RecoveryError("Project environment conflicts with the recovery project.")
    from google.auth import _cloud_sdk
    from google.oauth2.credentials import Credentials

    if not Path(_cloud_sdk.get_application_default_credentials_path()).is_file():
        raise RecoveryError("Complete the Google Cloud ADC consent prompt first.")
    credential = credentials.ApplicationDefault()
    resolved = credential.get_credential()
    if (not isinstance(resolved, Credentials)
            or credential.project_id not in (None, project)
            or resolved.quota_project_id != project):
        raise RecoveryError("Use Google user ADC with the ForeSeeMe quota project.")
    app = firebase_admin.initialize_app(
        credential, {"projectId": project, "httpTimeout": 12},
        name="foreseeme-admin-recovery",
    )
    if app.project_id != project:
        firebase_admin.delete_app(app)
        raise RecoveryError("Firebase Admin SDK resolved a different project.")
    return app


def _verify_recovery_identity(user, uid: str, email: str):
    if (not uid or user.uid != uid or user.email != email
            or not user.email_verified or user.disabled
            or getattr(user, "tenant_id", None)):
        raise RecoveryError("Account identity, verification or disabled state conflicts.")


def _recover_existing(app, *, email: str, expected_uid: str | None, inspect_only: bool):
    user = auth.get_user_by_email(email, app=app)
    uid = expected_uid or user.uid
    _verify_recovery_identity(user, uid, email)
    user = auth.get_user(uid, app=app)
    _verify_recovery_identity(user, uid, email)
    claims = dict(user.custom_claims or {})
    action = "read-only"
    if not inspect_only:
        if claims.get("admin") is True:
            action = "already-present"
        else:
            claims["admin"] = True
            auth.set_custom_user_claims(uid, claims, app=app)
            action = "restored"
        user = auth.get_user(uid, app=app)
        _verify_recovery_identity(user, uid, email)
        verified = user.custom_claims or {}
        if verified.get("admin") is not True or verified != claims:
            raise RecoveryError("Claim read-back conflicts. Inspect the account before retrying.")
    print(json.dumps({
        "projectId": app.project_id,
        "uid": user.uid,
        "email": user.email,
        "emailVerified": user.email_verified,
        "disabled": user.disabled,
        "providers": [provider.provider_id for provider in user.provider_data],
        "adminClaim": claims.get("admin") is True,
        "adminClaimPresent": "admin" in claims,
        "unrelatedClaimCount": len(claims.keys() - {"admin"}),
        # The Python Admin SDK does not expose the factor list on UserRecord.
        # Read only factor types from its Identity Toolkit response.
        "firebaseSecondFactors": [
            "phone" if "phoneInfo" in factor else "totp" if "totpInfo" in factor else "unknown"
            for factor in user._data.get("mfaInfo", [])
        ],
        "createdAtMs": user.user_metadata.creation_timestamp,
        "lastSignInAtMs": user.user_metadata.last_sign_in_timestamp,
        "lastRefreshAtMs": user.user_metadata.last_refresh_timestamp,
        "action": action,
    }))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Manage a Firebase admin claim.")
    parser.add_argument("identifier", help="Firebase UID or exact email")
    parser.add_argument("--revoke", action="store_true")
    parser.add_argument("--adc", action="store_true", help="Original administrator recovery")
    parser.add_argument("--project")
    parser.add_argument("--inspect", action="store_true", help="Read the original account only")
    parser.add_argument("--expected-uid", help="Previously verified original Firebase UID")
    args = parser.parse_args(argv)
    if not args.adc:
        if args.project or args.inspect or args.expected_uid:
            parser.error("--project, --inspect and --expected-uid require --adc")
        set_admin(args.identifier, grant=not args.revoke)
        return 0
    recovery_email = os.getenv("FORESEE_ADMIN_RECOVERY_EMAIL", "").strip()
    if (not recovery_email or args.identifier != recovery_email
            or args.revoke or args.project != RECOVERY_PROJECT
            or (not args.inspect and not args.expected_uid)):
        parser.error("ADC recovery requires FORESEE_ADMIN_RECOVERY_EMAIL, the matching email, "
                     "the explicit project and a verified UID before any write.")
    try:
        app = _recovery_app(args.project)
        try:
            _recover_existing(app, email=recovery_email, expected_uid=args.expected_uid,
                              inspect_only=args.inspect)
        finally:
            firebase_admin.delete_app(app)
    except auth.UserNotFoundError:
        logger.error("The original account was not found. Recovery stopped.")
        return 1
    except exceptions.PermissionDeniedError:
        logger.error(
            "Firebase denied access. Check firebaseauth.users.get for inspection "
            "and firebaseauth.users.update if an authorized claim restoration is needed."
        )
        return 1
    except RecoveryError as error:
        logger.error("Recovery stopped. %s", error)
        return 1
    except Exception as error:
        logger.error(
            "Recovery stopped (%s). Check the project, ADC authorization and the original account identity.",
            type(error).__name__,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
