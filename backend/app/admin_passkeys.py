"""WebAuthn ceremonies and transactional credential state for the admin API."""

import hashlib
import json
import os
import re
import secrets
import time
from datetime import datetime, timezone

from firebase_admin import firestore
from webauthn import (
    generate_authentication_options, generate_registration_options, options_to_json,
    verify_authentication_response, verify_registration_response,
)
from webauthn.helpers import (
    bytes_to_base64url, parse_authentication_credential_json, parse_client_data_json,
    parse_registration_credential_json,
)
from webauthn.helpers.cose import COSEAlgorithmIdentifier
from webauthn.helpers.exceptions import WebAuthnException
from webauthn.helpers.structs import (
    AuthenticatorSelectionCriteria, PublicKeyCredentialDescriptor, ResidentKeyRequirement,
    UserVerificationRequirement,
)

RP_ID = "foreseeme-83587.web.app"
CHALLENGE_SECONDS = 120
MAX_CREDENTIALS = 8


class PasskeyError(Exception):
    def __init__(self, code, status=403):
        self.code = code
        self.status = status


def configuration():
    rp = os.getenv("ADMIN_PASSKEY_RP_ID")
    fingerprint = os.getenv("ADMIN_PASSKEY_ANDROID_CERT_SHA256", "")
    project = os.getenv("FIREBASE_PROJECT_ID")
    mode = os.getenv("FIRESTORE_AUTH_MODE")
    local = os.getenv("ADMIN_RUNTIME_MODE") == "local_evaluation"
    development = (project == "demo-foreseeme" and mode == "emulator"
                   and all(re.fullmatch(r"(?:127\.0\.0\.1|localhost):[0-9]+", os.getenv(name, ""))
                           for name in ("FIREBASE_AUTH_EMULATOR_HOST", "FIRESTORE_EMULATOR_HOST")))
    if local:
        rp = RP_ID
        fingerprint = os.getenv("ADMIN_PASSKEY_EVALUATION_CERT_SHA256", "")
        allowed = (project == "foreseeme-83587" and mode == "adc"
                   and not any(os.getenv(name) for name in (
                       "FIREBASE_AUTH_EMULATOR_HOST", "FIRESTORE_EMULATOR_HOST",
                   )))
    elif development:
        rp = os.getenv("ADMIN_PASSKEY_DEV_RP_ID", "")
        fingerprint = os.getenv("ADMIN_PASSKEY_DEV_CERT_SHA256", "")
        allowed = rp != RP_ID and re.fullmatch(r"[a-z0-9-]+\.web\.app", rp)
    else:
        allowed = rp == RP_ID and project == "foreseeme-83587" and mode == "wif"
    if not allowed or not re.fullmatch(r"(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}", fingerprint):
        raise PasskeyError("passkeys_unavailable", 503)
    digest = bytes.fromhex(fingerprint.replace(":", ""))
    return rp, f"android:apk-key-hash:{bytes_to_base64url(digest)}"


def _read(ref, tx=None):
    return ref.get(transaction=tx, timeout=5).to_dict()


# Keep WebAuthn challenge and credential state in Firestore so admin elevation can verify a fresh, session-bound ceremony.
class Passkeys:
    def __init__(self, db, primary, config, event, session_key):
        self.db = db
        self.uid = primary["uid"]
        self.auth_time = primary["auth_time"]
        self.rp, self.origin = config
        self.event = event
        self.session_key = session_key
        self.account = db.collection("adminPasskeyAccounts").document(self.uid)
        self.cutoff = db.collection("sessionRevocations").document(self.uid)

    def _credential(self, key):
        return self.db.collection("adminPasskeyCredentials").document(key)

    def _challenge(self, key):
        return self.db.collection("adminPasskeyChallenges").document(key)

    def _registration_allowed(self, state, grant_hash, elevated_at, now):
        active = state.get("active", [])
        if len(active) >= MAX_CREDENTIALS:
            raise PasskeyError("passkey_limit", 409)
        if active:
            if (int(elevated_at) <= state.get("revokedThrough", -1)
                    or not 0 <= now - elevated_at < 300):
                raise PasskeyError("passkey_verification_required")
        elif (not grant_hash or not secrets.compare_digest(grant_hash, state.get("grantHash", ""))
              or not now < state.get("grantExpiresAt", 0) <= now + 900):
            raise PasskeyError("passkey_enrollment_code_required")

    def list(self):
        state = _read(self.account) or {}
        return {"enrolled": bool(state.get("active")), "credentials": [
            {"id": key, "createdAt": entry["createdAt"]}
            for key in state.get("active", [])
            if (entry := _read(self._credential(key))) and entry["uid"] == self.uid
            and entry["active"]
        ]}

    def enrolled(self):
        return bool((_read(self.account) or {}).get("active"))

    def start(self, purpose, *, grant=None, elevated_at=-1):
        now = time.time()
        state = _read(self.account) or {}
        active = state.get("active", [])
        grant_hash = hashlib.sha256(grant.encode()).hexdigest() if grant else ""
        challenge = secrets.token_bytes(32)
        descriptors = []
        for key in active:
            entry = _read(self._credential(key))
            if entry and entry["uid"] == self.uid and entry["active"]:
                descriptors.append(PublicKeyCredentialDescriptor(id=entry["credentialId"]))
        handle = state.get("handle")
        if purpose == "register":
            if not active and now - self.auth_time >= 300:
                raise PasskeyError("recent_primary_required")
            self._registration_allowed(state, grant_hash, elevated_at, now)
            handle = handle or secrets.token_bytes(32)
            options = generate_registration_options(
                rp_id=self.rp, rp_name="ForeSeeMe", user_id=handle,
                user_name="ForeSeeMe administrator", challenge=challenge,
                timeout=CHALLENGE_SECONDS * 1000, exclude_credentials=descriptors,
                supported_pub_key_algs=[COSEAlgorithmIdentifier.ECDSA_SHA_256],
                authenticator_selection=AuthenticatorSelectionCriteria(
                    resident_key=ResidentKeyRequirement.REQUIRED,
                    user_verification=UserVerificationRequirement.REQUIRED,
                ),
            )
        else:
            if not descriptors:
                raise PasskeyError("passkey_enrollment_required", 409)
            options = generate_authentication_options(
                rp_id=self.rp, challenge=challenge, timeout=CHALLENGE_SECONDS * 1000,
                allow_credentials=descriptors, user_verification=UserVerificationRequirement.REQUIRED,
            )
        key = secrets.token_hex(32)
        self._challenge(key).create({
            "uid": self.uid, "purpose": purpose, "authTime": self.auth_time,
            "origin": self.origin, "rp": self.rp, "challenge": challenge,
            "sessionKey": self.session_key, "sessionType": "firebase_primary",
            "expiresAt": datetime.fromtimestamp(now + CHALLENGE_SECONDS, timezone.utc),
            "handle": handle, "grantHash": grant_hash, "elevatedAt": elevated_at,
        }, timeout=5)
        return {"challengeId": key, "options": json.loads(options_to_json(options))}

    def _check_challenge(self, record, purpose, now):
        if (not record or record["uid"] != self.uid or record["purpose"] != purpose
                or record["authTime"] != self.auth_time or record["origin"] != self.origin
                or record["rp"] != self.rp or record.get("sessionKey") != self.session_key
                or record.get("sessionType") != "firebase_primary"):
            raise PasskeyError("passkey_challenge_invalid")
        if record["expiresAt"].timestamp() <= now:
            raise PasskeyError("passkey_challenge_expired", 409)

    def finish(self, purpose, key, response, *, elevated_at=-1):
        challenge_ref = self._challenge(key)
        record = _read(challenge_ref)
        self._check_challenge(record, purpose, time.time())
        state = _read(self.account) or {}
        expected = dict(expected_challenge=record["challenge"], expected_rp_id=self.rp,
                        expected_origin=self.origin, require_user_verification=True)
        registered = purpose == "register"
        try:
            parsed = (parse_registration_credential_json(response) if registered
                      else parse_authentication_credential_json(response))
            if parse_client_data_json(parsed.response.client_data_json).cross_origin:
                raise PasskeyError("passkey_verification_failed")
            if registered:
                if elevated_at != record["elevatedAt"]:
                    raise PasskeyError("passkey_verification_required")
                self._registration_allowed(state, record["grantHash"], elevated_at, time.time())
                verified = verify_registration_response(
                    credential=parsed, **expected,
                    supported_pub_key_algs=[COSEAlgorithmIdentifier.ECDSA_SHA_256],
                )
                credential_key = hashlib.sha256(verified.credential_id).hexdigest()
                previous = None
            else:
                credential_key = hashlib.sha256(parsed.raw_id).hexdigest()
                previous = _read(self._credential(credential_key))
                if (not previous or previous["uid"] != self.uid or not previous["active"]
                        or credential_key not in state.get("active", [])
                        or parsed.raw_id != previous["credentialId"]
                        or (parsed.response.user_handle is not None
                            and parsed.response.user_handle != state.get("handle"))):
                    raise PasskeyError("passkey_verification_failed")
                verified = verify_authentication_response(
                    credential=parsed, **expected, credential_public_key=previous["publicKey"],
                    credential_current_sign_count=previous["signCount"],
                )
        except (WebAuthnException, ValueError, TypeError, KeyError, IndexError, OverflowError):
            raise PasskeyError("passkey_verification_failed") from None
        credential_ref = self._credential(credential_key)
        audit_ref, audit_record = self.event(f"passkey_{purpose}", "success")

        @firestore.transactional
        def commit(tx):
            current_challenge = _read(challenge_ref, tx)
            current = _read(self.account, tx) or {}
            current_credential = _read(credential_ref, tx)
            cutoff = (_read(self.cutoff, tx) or {}).get("throughAuthTime", -1)
            now = time.time()
            self._check_challenge(current_challenge, purpose, now)
            issued = int(now)
            if self.auth_time <= cutoff or self.auth_time > now:
                raise PasskeyError("invalid_session", 401)
            if current_challenge != record or current_credential != previous:
                raise PasskeyError("passkey_verification_failed")
            active = current.get("active", [])
            if registered:
                if not active and now - self.auth_time >= 300:
                    raise PasskeyError("recent_primary_required")
                self._registration_allowed(current, record["grantHash"], elevated_at, now)
                if active and elevated_at <= cutoff:
                    raise PasskeyError("invalid_session", 401)
                if current.get("handle", record["handle"]) != record["handle"]:
                    raise PasskeyError("passkey_challenge_invalid")
                tx.create(credential_ref, {
                    "uid": self.uid, "credentialId": verified.credential_id,
                    "publicKey": verified.credential_public_key, "signCount": verified.sign_count,
                    "active": True, "createdAt": issued,
                })
                tx.set(self.account, {"active": [*active, credential_key], "handle": record["handle"],
                                      "grantHash": firestore.DELETE_FIELD,
                                      "grantExpiresAt": firestore.DELETE_FIELD}, merge=True)
            else:
                if credential_key not in active or issued <= current.get("revokedThrough", -1):
                    raise PasskeyError("passkey_verification_failed")
                tx.update(credential_ref, {"signCount": verified.new_sign_count})
            tx.delete(challenge_ref)
            tx.create(audit_ref, audit_record)
            return now

        return commit(self.db.transaction(max_attempts=3))

    def revoke(self, key, elevated_at):
        ref = self._credential(key)
        audit_ref, audit_record = self.event("passkey_revoke", "success")

        @firestore.transactional
        def commit(tx):
            state = _read(self.account, tx) or {}
            entry = _read(ref, tx)
            cutoff = (_read(self.cutoff, tx) or {}).get("throughAuthTime", -1)
            now = time.time()
            active = state.get("active", [])
            if (int(elevated_at) <= max(cutoff, state.get("revokedThrough", -1))
                    or not 0 <= now - elevated_at < 300):
                raise PasskeyError("invalid_session", 401)
            if key not in active or not entry or entry["uid"] != self.uid or not entry["active"]:
                raise PasskeyError("passkey_missing", 404)
            if len(active) <= 1:
                raise PasskeyError("last_passkey", 409)
            tx.update(ref, {"active": False})
            tx.update(self.account, {"active": [item for item in active if item != key],
                                     "revokedThrough": int(now)})
            tx.create(audit_ref, audit_record)

        commit(self.db.transaction(max_attempts=3))
