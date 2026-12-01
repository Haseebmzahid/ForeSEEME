"""Admin-only Firestore outbox for the risk dispatch job."""

from firebase_admin import firestore
from google.api_core.exceptions import AlreadyExists
from google.cloud.firestore_v1.base_query import FieldFilter

from app.jobs.alerting.delivery import (
    COLLECTION,
    claim_change,
    delivery_records,
    result_change,
    retry_start_change,
    summary_change,
)
from app.notification_registrations import COLLECTION as REGISTRATIONS
from app.notification_registrations import (
    Registration,
    RegistrationStore,
    registration_id,
)
from app.jobs.alerting.throttle import THROTTLE_WINDOW

EVENTS = "alertDispatchLog"


class FirestoreDeliveries:
    def __init__(self, db, lease=None):
        self._db = db
        self._lease = lease
        self._registrations = RegistrationStore(db)

    def _delivery(self, key):
        return self._db.collection(COLLECTION).document(key)

    def _event(self, event_id):
        return self._db.collection(EVENTS).document(event_id)

    def enqueue_dispatch(self, event_id, log, inbox, registrations, now):
        records = delivery_records(
            event_id, log["uid"], inbox["pushId"], registrations, now
        )
        if len(records) > 498:
            raise ValueError("One risk event exceeds the atomic registration limit")
        batch = self._db.batch()
        event = self._event(event_id)
        batch.create(
            event,
            {
                **log,
                "deliveryStates": {"queued": len(records)},
                "deliveryCounts": {},
            },
        )
        batch.create(
            self._db.collection("userAlerts")
            .document(log["uid"])
            .collection("items")
            .document(event_id),
            inbox,
        )
        for key, record in records.items():
            batch.create(self._delivery(key), {**record, "category": log["category"]})
        try:
            batch.commit(timeout=10)
        except AlreadyExists:
            if not event.get(timeout=5).exists:
                raise
            return False
        return True

    def dispatch_statuses(self, ids):
        if not ids:
            return {}
        return {
            snapshot.id: snapshot.to_dict()
            for snapshot in self._db.get_all(
                [self._event(key) for key in ids], timeout=10
            )
            if snapshot.exists
        }

    def skip_dispatch(self, event_id, body):
        try:
            self._event(event_id).create(body, timeout=5)
        except AlreadyExists:
            return False
        return True

    def due_deliveries(self, now, limit):
        return [
            snapshot.id
            for snapshot in self._db.collection(COLLECTION)
            .where(filter=FieldFilter("dueAt", "<=", now))
            .order_by("dueAt")
            .limit(limit)
            .get(timeout=10)
        ]

    def oldest_overdue_retry(self, now):
        rows = (
            self._db.collection(COLLECTION)
            .where(filter=FieldFilter("pendingRetryAt", "<=", now))
            .order_by("pendingRetryAt")
            .limit(1)
            .get(timeout=5)
        )
        return max(0, int((now - rows[0].get("pendingRetryAt")).total_seconds())) if rows else 0

    def _update(self, transaction, ref, row, change):
        event = self._event(row["eventId"])
        parent = event.get(transaction=transaction, timeout=5).to_dict()
        state = change["state"]
        retry_at = change.get("retryAt", row.get("retryAt"))
        summary = summary_change(parent, row["state"], change)
        transaction.update(
            ref,
            {
                **change,
                "dueAt": firestore.DELETE_FIELD
                if change["dueAt"] is None
                else change["dueAt"],
                "pendingRetryAt": retry_at
                if retry_at is not None and change["dueAt"] is not None
                else firestore.DELETE_FIELD,
            },
        )
        transaction.update(event, summary)
        if state == "suppressed" and not any(
            count for name, count in summary["deliveryStates"].items()
            if name != "suppressed"
        ):
            # All registration paths were suppressed. Keep the original
            # decision in the admin audit, and remove the now-stale inbox item.
            transaction.delete(
                self._db.collection("userAlerts").document(row["uid"])
                .collection("items").document(row["eventId"])
            )
        return {**row, **change}

    def claim_delivery(self, key, now):
        ref = self._delivery(key)

        @firestore.transactional
        def claim(transaction):
            if self._lease is not None:
                self._lease.fence(transaction)
            row = ref.get(transaction=transaction, timeout=5).to_dict()
            change = claim_change(row, now)
            return self._update(transaction, ref, row, change) if change else None

        return claim(self._db.transaction(max_attempts=5))

    def finish_delivery(self, key, attempt, result, now):
        ref = self._delivery(key)

        @firestore.transactional
        def finish(transaction):
            row = ref.get(transaction=transaction, timeout=5).to_dict()
            if not row or row["state"] != "in_flight" or row["attempts"] != attempt:
                return None
            change = result_change(row, result, now)
            self._update(transaction, ref, row, change)
            return change["state"]

        return finish(self._db.transaction(max_attempts=5))

    def start_retry(self, key, lease_id, now):
        ref = self._delivery(key)

        @firestore.transactional
        def start(transaction):
            if self._lease is not None:
                self._lease.fence(transaction)
            row = ref.get(transaction=transaction, timeout=5).to_dict()
            change = retry_start_change(row, lease_id, now)
            return self._update(transaction, ref, row, change) if change else None

        return start(self._db.transaction(max_attempts=5))

    def resolve_delivery_registration(self, row):
        key = row["registrationId"]
        doc = (
            self._db.collection(REGISTRATIONS).document(key).get(timeout=5).to_dict()
            or {}
        )
        token = doc.get("token")
        if not isinstance(token, str) or not token or registration_id(token) != key:
            return None
        registration = Registration(
            row["uid"], token, row["authTime"], row["generation"]
        )
        # Reuse the existing owner, generation and Module 9 cutoff checks.
        return registration if self._registrations.is_current(registration) else None

    def retry_is_throttled(self, row, now):
        snapshots = (
            self._db.collection(EVENTS)
            .where(filter=FieldFilter("uid", "==", row["uid"]))
            .where(filter=FieldFilter("category", "==", row["category"]))
            .where(filter=FieldFilter("status", "==", "sent"))
            .where(filter=FieldFilter("createdAt", ">=", now - THROTTLE_WINDOW))
            .order_by("createdAt", direction=firestore.Query.DESCENDING)
            .limit(2)
            .get(timeout=5)
        )
        return any(snapshot.id != row["eventId"] for snapshot in snapshots)

    def record_prune_failure(self, key):
        ref = self._delivery(key)

        @firestore.transactional
        def record(transaction):
            row = ref.get(transaction=transaction, timeout=5).to_dict()
            if row.get("pruneFailed"):
                return
            transaction.update(ref, {"pruneFailed": True})
            transaction.update(
                self._event(row["eventId"]),
                {
                    "deliveryCounts.prune_failed": firestore.Increment(1),
                },
            )

        record(self._db.transaction(max_attempts=5))
