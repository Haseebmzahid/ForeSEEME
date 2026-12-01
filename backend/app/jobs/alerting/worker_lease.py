"""Shared sending lease for regular and retry risk dispatch."""

from datetime import timedelta
from threading import Lock
from time import monotonic
from uuid import uuid4

from firebase_admin import firestore

LEASE_COLLECTION = "alertWorkerLeases"
LEASE_ID = "risk-dispatch"
LEASE_SECONDS = 60
RENEW_SECONDS = 10
DRAIN_SECONDS = 25


class LeaseLost(RuntimeError):
    pass


class WorkerLease:
    def __init__(self, db):
        self.db = db
        self.ref = db.collection(LEASE_COLLECTION).document(LEASE_ID)
        self.owner = uuid4().hex
        self.generation = None
        self._lock = Lock()
        self._valid_until = 0
        self._renew_at = 0
        self._lost = False

    def _change(self, action):
        @firestore.transactional
        def change(transaction):
            snapshot = self.ref.get(transaction=transaction, timeout=5)
            row = snapshot.to_dict() or {}
            now = snapshot.read_time
            generation = row.get("generation", 0)
            expires = row.get("expiresAt", now)
            if action == "acquire":
                if expires > now:
                    return None
                generation += 1
            elif row.get("owner") != self.owner or generation != self.generation or expires <= now:
                return None
            transaction.set(self.ref, {
                "owner": self.owner,
                "generation": generation,
                "expiresAt": now + timedelta(seconds=1 if action == "release" else LEASE_SECONDS),
            })
            return generation

        return change(self.db.transaction(max_attempts=3))

    def acquire(self):
        started = monotonic()
        self.generation = self._change("acquire")
        if self.generation is None:
            return False
        self._set_deadlines(started)
        return True

    def _set_deadlines(self, started):
        # Count from before the RPC so latency cannot extend local permission.
        self._valid_until = started + LEASE_SECONDS - DRAIN_SECONDS
        self._renew_at = started + RENEW_SECONDS

    def check(self):
        with self._lock:
            now = monotonic()
            if not self._lost and now < self._valid_until:
                if now < self._renew_at:
                    return
                try:
                    renewed = self._change("renew")
                except Exception as exc:
                    self._lost = True
                    raise LeaseLost("Could not renew risk dispatch lease") from exc
                if renewed is not None and monotonic() < self._valid_until:
                    self._set_deadlines(now)
                    return
            self._lost = True
            raise LeaseLost("Risk dispatch lease lost")

    def fence(self, transaction):
        """Validate ownership in the same transaction that claims a delivery."""
        snapshot = self.ref.get(transaction=transaction, timeout=5)
        row = snapshot.to_dict() or {}
        if (
            self._lost or monotonic() >= self._valid_until
            or row.get("owner") != self.owner or row.get("generation") != self.generation
            or row["expiresAt"] <= snapshot.read_time + timedelta(seconds=DRAIN_SECONDS)
        ):
            raise LeaseLost("Risk dispatch claim fenced out")

    def check_send_window(self):
        if self._lost or monotonic() >= self._valid_until:
            raise LeaseLost("Risk dispatch send window closed")

    def release(self):
        # Caller drains its executor before release. A lost owner leaves the
        # remaining margin intact and recovery uses Firestore's expiry.
        if not self._lost:
            self._change("release")
