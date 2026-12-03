"""Issue a UID-bound enrollment code after an operator verifies identity."""

import argparse
import hashlib
import re
import secrets
import time
from datetime import datetime, timezone

import firebase_admin
from firebase_admin import auth, credentials, firestore


def issue(db, uid, ticket, *, recover):
    code = secrets.token_urlsafe(32)
    account = db.collection("adminPasskeyAccounts").document(uid)
    cutoff = db.collection("sessionRevocations").document(uid)
    audit = db.collection("adminActivityLog").document()

    @firestore.transactional
    def commit(tx):
        state = account.get(transaction=tx, timeout=5).to_dict() or {}
        active = state.get("active", [])
        if bool(active) != recover:
            raise ValueError("Initial enrollment requires no active passkeys; recovery requires active passkeys")
        now = int(time.time())
        updated = {"grantHash": hashlib.sha256(code.encode()).hexdigest(), "grantExpiresAt": now + 600}
        if recover:
            through = (cutoff.get(transaction=tx, timeout=5).to_dict() or {}).get("throughAuthTime", -1)
            for key in active:
                tx.update(db.collection("adminPasskeyCredentials").document(key), {"active": False})
            tx.set(cutoff, {"throughAuthTime": max(through, now)}, merge=True)
            updated.update(active=[], revokedThrough=max(now, state.get("revokedThrough", -1)))
        tx.set(account, updated, merge=True)
        tx.create(audit, {
            "eventId": audit.id, "authorUid": "", "authorEmail": "", "target": uid,
            "action": "passkey_recovery_grant" if recover else "passkey_enrollment_grant",
            "outcome": "success", "summary": f"Operator approval {ticket}",
            "createdAt": datetime.now(timezone.utc).isoformat(), "recordedAt": firestore.SERVER_TIMESTAMP,
        })

    commit(db.transaction(max_attempts=3))
    return code


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", required=True, choices=["foreseeme-83587", "demo-foreseeme"])
    parser.add_argument("--uid", required=True)
    parser.add_argument("--ticket", required=True, help="Reference to the independently verified approval")
    parser.add_argument("--recover", action="store_true")
    args = parser.parse_args()
    if (not args.uid or len(args.uid) > 128 or "/" in args.uid or args.uid in {".", ".."}
            or not re.fullmatch(r"[a-zA-Z0-9_-]{1,80}", args.ticket)):
        parser.error("Invalid UID or ticket")
    app = firebase_admin.initialize_app(credentials.ApplicationDefault(), {"projectId": args.project})
    user = auth.get_user(args.uid, app=app)
    if user.disabled or not user.email_verified or (user.custom_claims or {}).get("admin") is not True:
        parser.error("Account must already be enabled, email-verified and an administrator")
    print(issue(firestore.client(app=app), user.uid, args.ticket, recover=args.recover))


if __name__ == "__main__":
    main()
