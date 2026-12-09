"""Durable risk-alert delivery and bounded processing."""

from __future__ import annotations

import logging
import math
import os
from collections import Counter, deque
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from itertools import islice
from threading import Lock
from time import monotonic, sleep
from uuid import uuid4

from app.jobs.alerting.messaging import PUSH_BODY, PUSH_TITLE, SendResult
from app.jobs.alerting.worker_lease import LeaseLost
from app.notification_registrations import registration_id

logger = logging.getLogger(__name__)
COLLECTION = "alertDeliveries"
LEASE = timedelta(minutes=2)
RETRY_DELAY = timedelta(seconds=60)
FINAL = {"sent", "undelivered", "token_invalid", "stale", "suppressed"}


def utc_now():
    return datetime.now(timezone.utc)


@dataclass(frozen=True)
class DeliveryLimits:
    batch_size: int = 64
    concurrency: int = 24
    requests_per_second: float = 120

    def __post_init__(self):
        if not 1 <= self.batch_size <= 500 or not 1 <= self.concurrency <= 64:
            raise ValueError("Invalid alert delivery batch size or concurrency")
        if (
            not math.isfinite(self.requests_per_second)
            or not 1 <= self.requests_per_second <= 120
        ):
            raise ValueError("Invalid alert delivery request rate")

    @classmethod
    def from_env(cls):
        return cls(
            int(os.getenv("ALERT_DELIVERY_BATCH_SIZE", "64")),
            int(os.getenv("ALERT_DELIVERY_CONCURRENCY", "24")),
            float(os.getenv("ALERT_DELIVERY_REQUESTS_PER_SECOND", "120")),
        )


def chunks(items, size):
    iterator = iter(items)
    while batch := list(islice(iterator, size)):
        yield batch


def delivery_key(event_id, token_id):
    return sha256(f"{event_id}/{token_id}".encode()).hexdigest()


def delivery_records(event_id, uid, push_id, registrations, now):
    records = {}
    for registration in registrations:
        if registration.uid != uid:
            raise ValueError("Registration owner does not match dispatch")
        token_id = registration_id(registration.token)
        key = delivery_key(event_id, token_id)
        records[key] = {
            "eventId": event_id,
            "uid": uid,
            "pushId": push_id,
            "registrationId": token_id,
            "generation": registration.generation,
            "authTime": registration.auth_time,
            "state": "queued",
            "attempts": 0,
            "dueAt": now,
        }
    return records


def claim_change(row, now):
    """An expired reservation is evidence of an uncertain outcome."""
    if not row or row["state"] in FINAL or row["dueAt"] > now:
        return None
    if row["state"] == "in_flight":
        return result_change(
            row, SendResult("failed", error="worker_interrupted", retryable=True), now
        )
    if row["state"] in {"retry_scheduled", "retry_claimed"}:
        return {
            "state": "retry_claimed",
            "retryLeaseId": uuid4().hex,
            "retryClaimedAt": now,
            "dueAt": now + LEASE,
        }
    return {
        "state": "in_flight",
        "attempts": row["attempts"] + 1,
        "claimedAt": now,
        "dueAt": now + LEASE,
        "initialClaimedAt": now,
    }


def retry_start_change(row, lease_id, now):
    if (
        not row
        or row["state"] != "retry_claimed"
        or row["dueAt"] <= now
        or row["retryLeaseId"] != lease_id
    ):
        return None
    return {
        "state": "in_flight",
        "attempts": 2,
        "retryStartedAt": now,
        "dueAt": now + LEASE,
    }


def result_change(row, result, now):
    attempt = row["attempts"]
    retry = attempt == 1 and result.retryable
    change = {
        "state": "retry_scheduled"
        if retry
        else ("undelivered" if result.status == "failed" else result.status),
        "dueAt": None,
        "initialResult" if attempt == 1 else "retryResult": {
            "status": result.status,
            "classification": result.error,
            "messageId": result.message_id,
            "finishedAt": now,
        },
    }
    if retry:
        delay = max(RETRY_DELAY, result.retry_after or timedelta())
        change["retryAt"] = change["dueAt"] = now + min(
            delay, datetime.max.replace(tzinfo=now.tzinfo) - now
        )
    else:
        change["undelivered"] = result.status not in {"sent", "suppressed"}
    return change


def summary_change(parent, old_state, change):
    counts = Counter(parent["deliveryStates"])
    counts[old_state] -= 1
    state = change["state"]
    counts[state] += 1
    summary = {
        "sent": counts["sent"],
        "failed": counts["undelivered"],
        "token_invalid": counts["token_invalid"],
        "stale": counts["stale"],
        "suppressed": counts["suppressed"],
        "retry_scheduled": counts["retry_scheduled"] + counts["retry_claimed"],
        "prune_failed": parent["deliveryCounts"].get("prune_failed", 0),
    }
    status = next(
        (
            label
            for key, label in (
                ("sent", "sent"),
                ("retry_scheduled", "retry_scheduled"),
                ("retry_claimed", "retry_scheduled"),
                ("queued", "queued"),
                ("in_flight", "queued"),
                ("undelivered", "failed"),
                ("token_invalid", "token_invalid"),
                ("suppressed", "suppressed"),
            )
            if counts[key]
        ),
        "skipped_no_token",
    )
    if message_id := (
        change.get("initialResult") or change.get("retryResult") or {}
    ).get("messageId"):
        message_id = parent.get("fcmMessageId") or message_id
    return {
        "deliveryStates": dict(counts),
        "deliveryCounts": summary,
        "status": status,
        "reason": {"sent": "fcm accepted", "failed": "fcm undelivered"}.get(
            status, status
        ),
        "fcmMessageId": message_id or parent.get("fcmMessageId"),
    }


class Pacer:
    def __init__(self, rate):
        self._interval = 1 / rate
        self._next = 0.0
        self._lock = Lock()
        self._starts = deque()
        self.total = 0
        self.peak = 0

    def __call__(self):
        with self._lock:
            if (delay := self._next - monotonic()) > 0:
                sleep(delay)
            started = monotonic()
            self._next = started + self._interval
            while self._starts and self._starts[0] <= started - 1:
                self._starts.popleft()
            self._starts.append(started)
            self.total += 1
            self.peak = max(self.peak, len(self._starts))


class DeliveryWorker:
    def __init__(self, repository, sender, limits, *, clock=utc_now, pace=None, lease=None):
        self.repository = repository
        self.sender = sender
        self.limits = limits
        self.clock = clock
        self.pace = pace if pace is not None else Pacer(limits.requests_per_second)
        self.lease = lease

    def drain(self, *, metrics=None, outcomes=None, can_take_page=None):
        """Process due work in fixed windows, including abandoned reservations."""
        counts = outcomes if outcomes is not None else Counter()
        if can_take_page is None or can_take_page():
            if self.lease is not None:
                self.lease.check()
            recovered, failed = self.repository.recover_fanout(self.clock(), self.limits.batch_size)
            if metrics is not None:
                if recovered:
                    metrics["fanout_recovered"] += recovered
                if failed:
                    metrics["fanout_retry_failed"] += failed
        with ThreadPoolExecutor(max_workers=self.limits.concurrency) as pool:
            while can_take_page is None or can_take_page():
                if self.lease is not None:
                    self.lease.check()
                ids = self.repository.due_deliveries(self.clock(), self.limits.batch_size)
                if not ids:
                    break
                if metrics is not None:
                    metrics["due_found"] += len(ids)
                storage_failed = False
                for claimed, state in pool.map(self._process_safely, ids):
                    if metrics is not None:
                        metrics["claimed"] += int(claimed)
                    if state is not None:
                        counts[state] += 1
                    storage_failed |= state == "storage_error"
                if storage_failed:
                    # Release the page so the scheduled worker can recover it.
                    # A stuck due row must not cause a tight retry loop.
                    break
        return counts

    def _process_safely(self, key):
        claimed = False
        try:
            if self.lease is not None:
                self.lease.check()
            row = self.repository.claim_delivery(key, self.clock())
            if row is None:
                return False, None
            claimed = row["state"] in {"in_flight", "retry_claimed"}
            return claimed, self._process(key, row)
        except LeaseLost:
            raise
        except Exception as exc:
            logger.error(
                "alert_delivery_storage_error",
                extra={"deliveryId": key, "errorType": type(exc).__name__},
            )
            return claimed, "storage_error"

    def _process(self, key, row):
        if row["state"] not in {"in_flight", "retry_claimed"}:
            return row["state"]
        registration = None
        result = None
        retry = row["state"] == "retry_claimed"
        try:
            if retry and self.repository.retry_is_throttled(row, self.clock()):
                result = SendResult("suppressed", error="throttled_by_another_event")
            else:
                registration = self.repository.resolve_delivery_registration(row)
                if registration is None:
                    result = SendResult("suppressed", error="registration_no_longer_current")
                elif reason := self.repository.eligibility_rejection(row, registration):
                    result = SendResult("suppressed", error=reason)
        except Exception as exc:
            logger.error("delivery_eligibility_read_failed",
                         extra={"errorType": type(exc).__name__})
            result = SendResult("failed", error="eligibility_read_failed", retryable=True)
        if retry:
            if self.lease is not None:
                self.lease.check()
            row = self.repository.start_retry(key, row["retryLeaseId"], self.clock())
            if row is None:
                return None
        if result is None:
            if self.lease is not None:
                self.lease.check()
            self.pace()
            if self.lease is not None:
                self.lease.check_send_window()
            if self.clock() >= row["dueAt"]:
                return None
            try:
                data = {
                    "recipientUid": row["uid"], "alertId": row["pushId"],
                    "notificationType": "risk_alert",
                }
                if registration.risk_sync:
                    data["riskSync"] = "1"
                result = self.sender.send(
                    token=registration.token,
                    title=PUSH_TITLE,
                    body=PUSH_BODY,
                    data=data,
                )
            except LeaseLost:
                raise
            except Exception as exc:
                result = self._failure(exc)

        # Persist the response before cleanup so pruning cannot hide a known outcome.
        state = self.repository.finish_delivery(
            key, row["attempts"], result, self.clock()
        )
        if state == "token_invalid":
            try:
                self.repository.prune_token(registration)
            except Exception as exc:
                logger.warning("notification_prune_error (%s)", type(exc).__name__)
                self.repository.record_prune_failure(key)
        return state

    @staticmethod
    def _failure(exc):
        from google.api_core.exceptions import DeadlineExceeded, ServiceUnavailable

        retryable = isinstance(
            exc, (TimeoutError, ConnectionError, DeadlineExceeded, ServiceUnavailable)
        )
        logger.warning(
            "alert_delivery_exception", extra={"errorType": type(exc).__name__}
        )
        return SendResult("failed", error="delivery_exception", retryable=retryable)
