"""Admin-only Firestore outbox for the risk dispatch job."""

import logging

from firebase_admin import firestore
from google.api_core.exceptions import AlreadyExists, FailedPrecondition
from google.cloud.firestore_v1.base_query import FieldFilter

from app.jobs.alerting.delivery import (
    COLLECTION,
    RETRY_DELAY,
    chunks,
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
from app.jobs.alerting.worker_lease import LeaseLost

EVENTS = "alertDispatchLog"
FANOUT_BATCH_SIZE = 200
logger = logging.getLogger(__name__)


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
        event = self._event(event_id)
        needs_fanout = registrations is None or bool(registrations)
        batch = self._db.batch()
        batch.create(
            event,
            {
                **log,
                "deliveryStates": {},
                "deliveryCounts": {},
                **({
                    "fanoutPushId": inbox["pushId"],
                    "fanoutDueAt": now + RETRY_DELAY,
                } if needs_fanout else {}),
            },
        )
        batch.create(
            self._db.collection("userAlerts")
            .document(log["uid"])
            .collection("items")
            .document(event_id),
            inbox,
        )
        try:
            batch.commit(timeout=10)
        except AlreadyExists:
            if not event.get(timeout=5).exists:
                raise
            return False

        if needs_fanout:
            try:
                self._stage_fanout(event, registrations, now)
            except LeaseLost:
                raise
            except Exception as exc:
                self._log_fanout_failure(event.id, exc)
        return True

    def _stage_fanout(self, event, registrations, now):
        parent = event.get(timeout=5).to_dict()
        push_id = (parent or {}).get("fanoutPushId")
        if push_id is None:
            return
        uid = parent["uid"]
        if registrations is None:
            registrations = self._registrations.for_user(uid)
        records = delivery_records(event.id, uid, push_id, registrations, now)
        # A committed cursor covers all earlier keys. Stable keys and a
        # cursor in the same transaction prevent retries from resetting rows
        # that the delivery worker may already have processed.
        remaining = sorted(key for key in records if key > parent.get("fanoutCursor", ""))
        for keys in chunks(remaining, FANOUT_BATCH_SIZE):
            self._stage_fanout_chunk(event, [(key, records[key]) for key in keys])
        self._stage_fanout_chunk(event, [])

    def _stage_fanout_chunk(self, event, records):
        if self._lease is not None:
            self._lease.check()

        @firestore.transactional
        def stage(transaction):
            parent = event.get(transaction=transaction, timeout=5).to_dict() or {}
            if "fanoutPushId" not in parent:
                return
            if not records:
                update = {
                    "fanoutPushId": firestore.DELETE_FIELD,
                    "fanoutDueAt": firestore.DELETE_FIELD,
                    "fanoutCursor": firestore.DELETE_FIELD,
                }
                if not parent["deliveryStates"]:
                    update.update(
                        status="skipped_no_token",
                        reason="no current delivery registration",
                    )
                transaction.update(event, update)
                return

            cursor = parent.get("fanoutCursor", "")
            pending = [(key, row) for key, row in records if key > cursor]
            if not pending:
                return
            for key, row in pending:
                transaction.create(self._delivery(key), {**row, "category": parent["category"]})
            update = {
                "fanoutCursor": pending[-1][0],
                "deliveryStates.queued": firestore.Increment(len(pending)),
            }
            if parent["status"] not in {"sent", "retry_scheduled"}:
                update.update(status="queued", reason="queued")
            transaction.update(event, update)

        stage(self._db.transaction(max_attempts=5))

    def recover_fanout(self, now, limit):
        """Resume interrupted staging even if the risk transition has passed."""
        try:
            snapshots = (
                self._db.collection(EVENTS)
                .where(filter=FieldFilter("fanoutDueAt", "<=", now))
                .order_by("fanoutDueAt")
                .limit(limit)
                .get(timeout=10)
            )
        except Exception as exc:
            logger.warning("dispatch_fanout_queue_unavailable", extra={"errorType": type(exc).__name__})
            return 0, 1

        recovered = failed = 0
        for snapshot in snapshots:
            if self._lease is not None:
                self._lease.check()
            try:
                # Postpone failed events so they cannot monopolize the next page.
                snapshot.reference.update(
                    {"fanoutDueAt": now + RETRY_DELAY},
                    option=self._db.write_option(last_update_time=snapshot.update_time),
                    timeout=5,
                )
            except FailedPrecondition:
                continue
            except Exception as exc:
                failed += 1
                self._log_fanout_failure(snapshot.id, exc)
                continue
            try:
                self._stage_fanout(snapshot.reference, None, now)
                recovered += 1
            except LeaseLost:
                raise
            except Exception as exc:
                failed += 1
                self._log_fanout_failure(snapshot.id, exc)
        return recovered, failed

    @staticmethod
    def _log_fanout_failure(event_id, error):
        logger.warning("dispatch_fanout_deferred", extra={
            "eventId": event_id, "errorType": type(error).__name__,
        })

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
            row["uid"], token, row["authTime"], row["generation"],
            risk_sync=doc.get("riskSync") is True,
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
