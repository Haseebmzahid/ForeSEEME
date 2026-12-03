import hashlib
import json
import os
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from uuid import uuid4

import cbor2
import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient
from webauthn.helpers import base64url_to_bytes, bytes_to_base64url

from app import admin_api, admin_passkeys
from scripts.issue_admin_passkey_code import issue
from test_notification_registrations import MemoryFirestore, Ref

NOW = 1_800_000_000
RP = admin_passkeys.RP_ID
ORIGIN = "android:apk-key-hash:" + bytes_to_base64url(bytes(32))


class WriteRef(Ref):
    @property
    def id(self):
        return self.path[-1]

    def document(self, name=None):
        return WriteRef(self.db, (*self.path, name or uuid4().hex))

    def create(self, data, **_):
        assert self.path not in self.db.documents
        self.db.documents[self.path] = data


class Transactions(MemoryFirestore):
    def collection(self, name):
        return WriteRef(self, (name,))

    def transaction(self, **_):
        pending = []

        def put(ref, data, merge):
            record = self.documents.get(ref.path, {}).copy() if merge else {}
            for key, value in data.items():
                if value is admin_passkeys.firestore.DELETE_FIELD:
                    record.pop(key, None)
                else:
                    record[key] = value
            self.documents[ref.path] = record

        return SimpleNamespace(
            pending=pending,
            set=lambda ref, data, merge=False: pending.append(lambda: put(ref, data, merge)),
            create=lambda ref, data: pending.append(lambda: ref.create(data)),
            update=lambda ref, data: pending.append(lambda: put(ref, data, True)),
            delete=lambda ref: pending.append(lambda: self.documents.pop(ref.path)),
        )


@pytest.fixture
def service(monkeypatch):
    db = Transactions()
    clock = SimpleNamespace(now=NOW)
    primary = {"uid": "alice", "admin": True, "email_verified": True, "auth_time": NOW - 10,
               "firebase": {"sign_in_provider": "password"}}
    elevated = {**primary, "auth_time": NOW, "admin_mfa": True, "admin_mfa_at": NOW}
    live = SimpleNamespace(disabled=False, email_verified=True, custom_claims={"admin": True})
    tokens = {"primary": primary, "elevated": elevated, "other": {**primary, "uid": "bob"}}
    registry = admin_api.AdminSessions()
    monkeypatch.setattr(admin_api, "admin_sessions", registry)

    def verify(token, *, check_revoked):
        assert check_revoked
        if token == "revoked":
            raise admin_api.auth.RevokedIdTokenError("revoked")
        return tokens[token]

    def transactional(fn):
        def commit(tx):
            result = fn(tx)
            for write in tx.pending:
                write()
            return result
        return commit

    monkeypatch.setattr(admin_api, "db_client", lambda: db)
    monkeypatch.setattr(admin_api, "passkey_configuration", lambda: (RP, ORIGIN))
    monkeypatch.setattr(admin_api.time, "time", lambda: clock.now)
    monkeypatch.setattr(admin_api.auth, "verify_id_token", verify)
    monkeypatch.setattr(admin_api.auth, "get_user", lambda _: live)
    monkeypatch.setattr(admin_passkeys.firestore, "transactional", transactional)
    client = TestClient(admin_api.app, base_url="https://testserver")

    def bind(token="primary"):
        response = client.post("/v1/admin/session/bind", headers={"Authorization": f"Bearer {token}"})
        assert response.status_code == 200, response.text
        return response.json()["handle"]

    handle = bind()

    def post(path, body=None, *, token="primary", step=False, session=None):
        headers = {"Authorization": f"Bearer {token}", admin_api.SESSION_HEADER: session or handle}
        return client.post(f"/v1/passkeys/{path}", json=body, headers=headers)

    return SimpleNamespace(db=db, clock=clock, primary=primary, elevated=elevated, live=live,
                           post=post, client=client, handle=handle, bind=bind, tokens=tokens,
                           registry=registry)


class Authenticator:
    def __init__(self):
        self.private = ec.generate_private_key(ec.SECP256R1())
        self.id = uuid4().bytes

    def response(self, options, *, register=False, rp=RP, origin=ORIGIN, uv=True, up=True,
                 challenge=None, valid_signature=True, counter=0):
        client = json.dumps({"type": "webauthn.create" if register else "webauthn.get",
                             "challenge": challenge or options["challenge"], "origin": origin}).encode()
        flags = (1 if up else 0) | (4 if uv else 0) | (64 if register else 0)
        data = hashlib.sha256(rp.encode()).digest() + bytes([flags]) + counter.to_bytes(4, "big")
        response = {"clientDataJSON": bytes_to_base64url(client)}
        if register:
            numbers = self.private.public_key().public_numbers()
            cose = {1: 2, 3: -7, -1: 1, -2: numbers.x.to_bytes(32, "big"), -3: numbers.y.to_bytes(32, "big")}
            data += bytes(16) + len(self.id).to_bytes(2, "big") + self.id + cbor2.dumps(cose)
            response["attestationObject"] = bytes_to_base64url(cbor2.dumps({
                "fmt": "none", "authData": data, "attStmt": {},
            }))
        else:
            signature = self.private.sign(data + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256()))
            response.update(authenticatorData=bytes_to_base64url(data),
                            signature=bytes_to_base64url(signature if valid_signature else b"invalid"))
        encoded = bytes_to_base64url(self.id)
        return {"id": encoded, "rawId": encoded, "type": "public-key", "response": response}


def enroll(service, device, *, backup=False, recover=False):
    body = {} if backup else {"enrollmentCode": issue(service.db, "alice", "fixture", recover=recover)}
    response = service.post("registration/options", body, step=backup)
    assert response.status_code == 200, response.text
    options = response.json()
    result = service.post("registration/verify", {
        "challengeId": options["challengeId"], "credential": device.response(options["options"], register=True),
    }, step=backup)
    assert result.json() == {"registered": True}, result.text
    return options


@pytest.mark.parametrize(("token", "claims", "role", "code"), [
    ("primary", {"admin": False}, True, "admin_required"),
    ("primary", {"email_verified": False}, True, "verified_email_required"),
    ("revoked", {}, True, "invalid_session"),
    ("primary", {}, False, "admin_required"),
    ("elevated", {}, True, "primary_session_required"),
])
def test_registration_requires_live_primary_admin(service, token, claims, role, code):
    service.primary.update(claims)
    service.live.custom_claims["admin"] = role
    assert service.post("registration/options", {}, token=token).json()["detail"]["code"] == code
    assert not any(key[0] == "adminPasskeyChallenges" for key in service.db.documents)


@pytest.mark.parametrize("mismatch", [
    {"origin": "https://foreseeme-83587.web.app"}, {"rp": "wrong.example"},
    {"challenge": "YWJj"}, {"uv": False}, {"up": False},
    {"valid_signature": False},
])
def test_invalid_assertions_are_denied_and_audited(service, mismatch):
    authenticator = Authenticator()
    enroll(service, authenticator)
    options = service.post("authentication/options").json()
    payload = {"challengeId": options["challengeId"],
               "credential": authenticator.response(options["options"], **mismatch)}
    result = service.post("authentication/verify", payload)
    assert result.json()["detail"]["code"] == "passkey_verification_failed"
    assert any(event.get("outcome") == "failure" for event in service.db.documents.values())
    for _ in range(5):
        assert service.post("authentication/verify", payload).status_code == 403
    assert service.post("authentication/verify", payload).status_code == 429


def test_assertion_consumption_expiry_ownership_and_zero_counter(service):
    authenticator = Authenticator()
    enroll(service, authenticator)
    options = service.post("authentication/options").json()
    payload = {"challengeId": options["challengeId"], "credential": authenticator.response(options["options"])}
    record = service.db.documents["adminPasskeyChallenges", options["challengeId"]]
    record["expiresAt"] = datetime.fromtimestamp(NOW, timezone.utc)
    assert service.post("authentication/verify", payload).json()["detail"]["code"] == "passkey_challenge_expired"
    record["expiresAt"] += timedelta(seconds=30)
    record["uid"] = "bob"
    assert service.post("authentication/verify", payload, token="other").json()["detail"]["code"] == "admin_session_required"
    record["uid"] = "alice"
    response = service.post("authentication/verify", payload)
    assert response.json() == {"expiresAt": (NOW + 300) * 1000}
    assert response.headers["cache-control"] == "no-store"
    assert service.post("authentication/verify", payload).json()["detail"]["code"] == "passkey_challenge_invalid"



def test_bootstrap_backup_recovery_and_revocation(service):
    assert service.post("registration/options", {}).json()["detail"]["code"] == "passkey_enrollment_code_required"
    first, backup = Authenticator(), Authenticator()
    enroll(service, first)
    first_key = hashlib.sha256(first.id).hexdigest()
    assert service.post("registration/options", {}).json()["detail"]["code"] == "passkey_verification_required"
    start = service.post("authentication/options").json()
    assert service.post("authentication/verify", {"challengeId": start["challengeId"],
        "credential": first.response(start["options"])}).status_code == 200
    assert service.post("revoke", {"credentialId": first_key}).json()["detail"]["code"] == "last_passkey"
    service.clock.now += 60
    enroll(service, backup, backup=True)
    assert len(service.post("list").json()["credentials"]) == 2
    assert service.post("revoke", {"credentialId": first_key}).status_code == 200
    assert service.post("list").status_code == 401
    service.clock.now += 60
    second = service.bind()
    options = service.post("authentication/options", session=second).json()
    assert [base64url_to_bytes(entry["id"]) for entry in options["options"]["allowCredentials"]] == [backup.id]
    assert service.post("authentication/verify", {"challengeId": options["challengeId"],
                        "credential": backup.response(options["options"])}, session=second).status_code == 200
    recovery = issue(service.db, "alice", "recovery-fixture", recover=True)
    assert service.post("registration/options", {"enrollmentCode": recovery}).status_code == 401
    service.clock.now += 1
    service.primary["auth_time"] = service.clock.now
    assert service.post("registration/options", {"enrollmentCode": recovery}, session=service.bind()).status_code == 200


def test_ordinary_token_cannot_call_admin_writes(service):
    response = service.client.post("/v1/overrides/example/clear", headers={"Authorization": "Bearer primary"})
    assert response.status_code == 401
    assert response.json()["detail"]["code"] == "admin_session_required"


def test_only_the_handle_that_verified_can_read_and_refresh(service, monkeypatch):
    device = Authenticator()
    enroll(service, device)
    second = service.bind()
    assert service.handle != second
    options = service.post("authentication/options").json()
    payload = {"challengeId": options["challengeId"], "credential": device.response(options["options"])}
    assert service.post("authentication/verify", payload, session=second).status_code == 403
    assert service.post("authentication/verify", payload).status_code == 200
    assert service.post("authentication/verify", payload).status_code == 403

    monkeypatch.setattr(admin_api.admin_reads, "dashboard", lambda db: {
        "heartbeats": [], "alertVolume": 9, "accounts": None,
        "deployedModel": None, "latestModel": None,
    })

    def dashboard(handle, token="primary"):
        headers = {"Authorization": f"Bearer {token}"}
        if handle:
            headers[admin_api.SESSION_HEADER] = handle
        return service.client.get("/v1/admin/dashboard", headers=headers)

    assert dashboard(service.handle).json()["alertVolume"] == 9
    assert dashboard(second).status_code == 403
    assert dashboard(None).status_code == 401
    assert dashboard("A" * 43).status_code == 401
    assert dashboard(service.handle, "other").status_code == 401
    assert dashboard(service.bind()).status_code == 403

    service.tokens["refreshed"] = {**service.primary, "iat": NOW + 200}
    service.clock.now = NOW + 299
    assert dashboard(service.handle, "refreshed").status_code == 200
    service.clock.now = NOW + 300
    assert dashboard(service.handle, "refreshed").status_code == 403
    service.registry._sessions[service.registry.digest(service.handle)].expires = 0
    assert dashboard(service.handle).status_code == 401

    monkeypatch.setattr(admin_api, "admin_sessions", admin_api.AdminSessions())
    assert dashboard(second).status_code == 401


@pytest.mark.parametrize(("role", "disabled", "expected"), [(False, False, 403), (True, True, 401)])
def test_live_role_or_disablement_invalidates_elevation(service, role, disabled, expected):
    device = Authenticator()
    enroll(service, device)
    start = service.post("authentication/options").json()
    assert service.post("authentication/verify", {"challengeId": start["challengeId"],
        "credential": device.response(start["options"])}).status_code == 200
    service.live.custom_claims["admin"] = role
    service.live.disabled = disabled
    assert service.post("list").status_code == expected
    service.live.custom_claims["admin"] = True
    service.live.disabled = False
    assert service.post("list").status_code == 401


def test_production_does_not_use_debug_configuration(monkeypatch):
    monkeypatch.setenv("FIREBASE_PROJECT_ID", "foreseeme-83587")
    monkeypatch.setenv("FIRESTORE_AUTH_MODE", "wif")
    monkeypatch.setenv("ADMIN_PASSKEY_RP_ID", RP)
    monkeypatch.delenv("ADMIN_PASSKEY_ANDROID_CERT_SHA256", raising=False)
    monkeypatch.setenv("ADMIN_PASSKEY_DEV_CERT_SHA256", ":".join(["00"] * 32))
    with pytest.raises(admin_passkeys.PasskeyError):
        admin_passkeys.configuration()


@pytest.mark.skipif(
    not (os.getenv("FIREBASE_AUTH_EMULATOR_HOST") and os.getenv("FIRESTORE_EMULATOR_HOST")
         and os.getenv("FIREBASE_PROJECT_ID") == "demo-foreseeme"),
    reason="Requires both demo Firebase emulators",
)
def test_real_emulators_elevate_bound_handle_and_revoke(monkeypatch):
    from test_admin_emulator import emulator_client, enroll_and_sign_in, password_sign_in

    db = admin_api.db_client()
    auth = admin_api.auth
    uid = "passkey-" + uuid4().hex
    email, password = f"{uid}@example.test", uuid4().hex
    auth.create_user(uid=uid, email=email, password=password, email_verified=True)
    auth.set_custom_user_claims(uid, {"admin": True})
    client = TestClient(admin_api.app, base_url="https://testserver")
    account = db.collection("adminPasskeyAccounts").document(uid)
    cutoff = db.collection("sessionRevocations").document(uid)

    try:
        with emulator_client() as http:
            original = password_sign_in(http, email, password)
            original.raise_for_status()
            first_factor = original.json()["idToken"]
            primary = {"Authorization": "Bearer " + first_factor}
            assert client.post("/v1/overrides/Lahore/clear", headers=primary).status_code == 401
            elevated = enroll_and_sign_in(first_factor, uid, monkeypatch)
            verified = auth.verify_id_token(first_factor, check_revoked=True)
            assert verified["uid"] == uid and verified["admin"] is True and "admin_mfa" not in verified
            assert client.post("/v1/passkeys/list", headers=elevated).status_code == 200
            assert client.post("/v1/session/logout", headers=primary).status_code == 204
            assert client.post("/v1/passkeys/list", headers=elevated).status_code == 401
    finally:
        for key in (account.get().to_dict() or {}).get("active", []):
            db.collection("adminPasskeyCredentials").document(key).delete()
        account.delete()
        cutoff.delete()
        auth.delete_user(uid)
