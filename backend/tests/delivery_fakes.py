"""Thread-safe in-memory storage seam for backend dispatch tests."""

from threading import RLock

from app.jobs.alerting.delivery import (
    claim_change,
    delivery_records,
    result_change,
    retry_start_change,
    summary_change,
)
from app.jobs.alerting.throttle import THROTTLE_WINDOW
from app.notification_registrations import registration_id


class MemoryDeliveries:
    def __init__(self):
        self.delivery_lock = RLock()
        self.deliveries = {}
        self.registrations = {}

    def enqueue_dispatch(self, event_id, log, inbox, registrations, now):
        with self.delivery_lock:
            if event_id in self.logs:
                return False
            rows = delivery_records(
                event_id, log["uid"], inbox["pushId"], registrations, now
            )
            self.logs[event_id] = {
                **log,
                "deliveryStates": {"queued": len(rows)} if rows else {},
                "deliveryCounts": {},
            }
            self.alerts[(log["uid"], event_id)] = inbox
            for registration in registrations:
                self.registrations[
                    (registration.uid, registration_id(registration.token))
                ] = registration
            self.deliveries.update(
                {key: {**row, "category": log["category"]} for key, row in rows.items()}
            )
            return True

    def recently_published(self, uid, category, since):
        with self.delivery_lock:
            return any(
                owner == uid and item["category"] == category and item["createdAt"] >= since
                for (owner, _), item in self.alerts.items()
            )

    def skip_dispatch(self, event_id, body):
        with self.delivery_lock:
            if event_id in self.logs:
                return False
            self.logs[event_id] = body
            return True

    def recover_fanout(self, now, limit):
        return 0, 0

    def dispatch_statuses(self, ids):
        with self.delivery_lock:
            return {key: self.logs[key].copy() for key in ids if key in self.logs}

    def due_deliveries(self, now, limit):
        with self.delivery_lock:
            due = [
                (row["dueAt"], key)
                for key, row in self.deliveries.items()
                if row["dueAt"] is not None and row["dueAt"] <= now
            ]
        due.sort()
        return [key for _, key in due[:limit]]

    def _update(self, row, change):
        parent = self.logs[row["eventId"]]
        parent.update(summary_change(parent, row["state"], change))
        row.update(change)
        return row.copy()

    def claim_delivery(self, key, now):
        with self.delivery_lock:
            row = self.deliveries[key]
            change = claim_change(row, now)
            return self._update(row, change) if change else None

    def finish_delivery(self, key, attempt, result, now):
        with self.delivery_lock:
            row = self.deliveries[key]
            if row["state"] != "in_flight" or row["attempts"] != attempt:
                return None
            return self._update(row, result_change(row, result, now))["state"]

    def start_retry(self, key, lease_id, now):
        with self.delivery_lock:
            row = self.deliveries[key]
            change = retry_start_change(row, lease_id, now)
            return self._update(row, change) if change else None

    def resolve_delivery_registration(self, row):
        registration = self.registrations.get((row["uid"], row["registrationId"]))
        if (
            registration
            and registration.generation == row["generation"]
            and registration.auth_time == row["authTime"]
            and self.is_current_registration(registration)
        ):
            return registration
        return None

    def eligibility_rejection(self, row, registration):
        return None

    def retry_is_throttled(self, row, now):
        with self.delivery_lock:
            return any(
                key != row["eventId"]
                and log.get("uid") == row["uid"]
                and log.get("category") == row["category"]
                and log["status"] == "sent"
                and log["createdAt"] >= now - THROTTLE_WINDOW
                for key, log in self.logs.items()
            )

    def record_prune_failure(self, key):
        with self.delivery_lock:
            row = self.deliveries[key]
            row["pruneFailed"] = True
            self.logs[row["eventId"]]["deliveryCounts"]["prune_failed"] += 1
