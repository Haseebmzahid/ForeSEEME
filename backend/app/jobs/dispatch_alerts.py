"""Personalized alert dispatch engine (Sprint 4, Prompt 2).

Scheduled backend job (sibling of ``compute_risk``) that turns a city risk
*transition* into a personalized, consented inbox alert with a **cited**
recommendation, then audits the attempt (``alertDispatchLog``) and writes the
in-app inbox doc (``userAlerts``) before delivery. Runs only on the backend via the
firebase-admin service account; **Flutter never dispatches**.

The existing targeting predicate, per-estimate idempotency key, 24-hour
throttle, and registration ownership checks apply to the Firestore outbox.
See ``docs/alert_dispatch_design.md`` for worker scheduling and audit states.

Cloud Run Job entry points::

    python -m app.jobs.dispatch_alerts
    python -m app.jobs.dispatch_alerts --deliveries-only --watch-seconds 70
"""

from __future__ import annotations

import argparse
import logging
import os
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime, timezone
from time import monotonic, perf_counter, sleep
from typing import Protocol
from uuid import uuid4

from app.jobs import observability
from app.jobs.alerting import recommendation_lookup, targeting, throttle
from app.jobs.alerting.delivery import DeliveryLimits, DeliveryWorker, chunks, utc_now
from app.jobs.alerting.firestore_deliveries import FirestoreDeliveries
from app.jobs.alerting.worker_lease import LeaseLost, WorkerLease
from app.jobs.alerting.messaging import (
    FcmSender,
    PUSH_BODY,
    PUSH_TITLE,
    SendResult,
    SingleAttemptFcmSender,
    build_inbox_copy,
)
from app.jobs.alerting.recommendation_lookup import Recommendation
from app.jobs.alerting.targeting import CityRisk, Target, TargetUser
from app.jobs.alerting.throttle import ThrottleDecision
from app.notification_registrations import Registration, RegistrationStore
from ml.pipelines import clean

logger = logging.getLogger("foreseeme.jobs.dispatch_alerts")

JOB_NAME = "dispatch_alerts"
RETRY_JOB_NAME = "dispatch_alert_retries"
REGULAR_LEASE_WAIT_SECONDS = 90
COLLECTION_RISK = "riskEstimates"
COLLECTION_LOG = "alertDispatchLog"
COLLECTION_USER_ALERTS = "userAlerts"
THROTTLE_WINDOW = throttle.THROTTLE_WINDOW

_REASONS = {
    "sent": "delivered",
    "token_invalid": "fcm token unregistered",
    "failed": "fcm send failed",
    "skipped_no_token": "no current delivery registration",
    "skipped_idempotent": "already dispatched for this estimate",
    "skipped_throttled": "within 24h of a prior alert for this category",
}


# --- Seams (injected; the whole job runs offline against fakes) -------------


class RiskHistoryProvider(Protocol):
    """Latest + previous estimate for a city (newest first)."""

    def latest_two(
        self, city: str
    ) -> tuple[CityRisk | None, CityRisk | None]: ...


class UserDirectory(Protocol):
    """Users whose profile city matches, with token + preferences."""

    def users_in_city(self, city: str) -> list[TargetUser]: ...


class DispatchRepository(Protocol):
    """Reads + idempotent writes for the audit log/inbox, plus token hygiene."""

    def write_dispatch_log(self, log_id: str, body: dict) -> None: ...

    def write_user_alert(self, uid: str, alert_id: str, body: dict) -> None: ...

    # Ledger reads for the throttle/idempotency gate (Prompt 3).
    def has_dispatch(self, log_id: str) -> bool: ...

    def recently_published(self, uid: str, category: str, since: datetime) -> bool: ...

    # Token hygiene (Prompt 3): drop a token FCM reported as unregistered.
    def is_current_registration(self, registration: Registration) -> bool: ...

    def prune_token(self, registration: Registration) -> None: ...

    # Concurrency gate (M7.4): atomically create-if-absent the log doc right
    # before send, so two overlapping dispatch runs can't both pass the
    # (non-atomic) `has_dispatch` check and both send. Returns True iff this
    # call won the claim; False means another run already claimed it.
    def claim_dispatch(self, log_id: str, now: datetime) -> bool: ...


class RiskDispatchRepository(DispatchRepository, Protocol):
    def enqueue_dispatch(self, event_id, log, inbox, registrations, now) -> bool: ...
    def skip_dispatch(self, event_id, body) -> bool: ...
    def dispatch_statuses(self, ids): ...
    def recover_fanout(self, now, limit): ...
    def due_deliveries(self, now, limit): ...
    def oldest_overdue_retry(self, now): ...
    def claim_delivery(self, key, now): ...
    def finish_delivery(self, key, attempt, result, now): ...
    def start_retry(self, key, lease_id, now): ...
    def resolve_delivery_registration(self, row): ...
    def eligibility_rejection(self, row, registration) -> str | None: ...
    def retry_is_throttled(self, row, now) -> bool: ...
    def record_prune_failure(self, key): ...


@dataclass
class DispatchOutcome:
    uid: str
    city: str
    category: str
    status: str
    log_id: str | None = None
    failed_deliveries: int = 0


@dataclass
class DispatchTimings:
    targeting: float = 0
    enqueue: float = 0
    delivery: float = 0
    metrics: Counter = field(default_factory=lambda: Counter(
        targeting_completed=0, targeting_failed=0, eligible=0, queued=0,
    ))


# --- Orchestration ----------------------------------------------------------


# Read published risk history, select recipients and stage their inbox entries and per-device deliveries before the delivery worker sends them.
def run(
    *,
    history: RiskHistoryProvider,
    directory: UserDirectory,
    sender: FcmSender,
    repository: RiskDispatchRepository,
    cities: list[dict],
    now: datetime,
    limits: DeliveryLimits = DeliveryLimits(),
    clock=utc_now,
    pace=None,
    lease=None,
    timings: DispatchTimings | None = None,
) -> list[DispatchOutcome]:
    phases = timings if timings is not None else DispatchTimings()
    outcomes = []
    with ThreadPoolExecutor(max_workers=limits.concurrency) as pool:
        for city in cities:
            if lease is not None:
                lease.check()
            name = city["name"]
            started = perf_counter()
            try:
                targets = _city_targets(name, history, directory)
            except Exception as exc:
                phases.metrics["targeting_failed"] += 1
                logger.error("dispatch_targeting_failed",
                             extra={"city": name, "errorType": type(exc).__name__})
                continue
            phases.targeting += perf_counter() - started
            phases.metrics["targeting_completed"] += 1
            phases.metrics["eligible"] += len(targets)
            started = perf_counter()
            for batch in chunks(targets, limits.batch_size):
                if lease is not None:
                    lease.check()
                outcomes.extend(pool.map(lambda item: _enqueue_safely(item, repository, now), batch))
            phases.enqueue += perf_counter() - started

    started = perf_counter()
    phases.metrics["queued"] = sum(o.status == "queued" for o in outcomes)
    counts = DeliveryWorker(repository, sender, limits, clock=clock, pace=pace, lease=lease).drain(
        metrics=phases.metrics
    )
    phases.metrics.update({f"delivery_{key}": count for key, count in counts.items()})
    logger.info("risk_delivery_results", extra={"deliveryStates": dict(counts)})
    queued = (outcome for outcome in outcomes if outcome.status == "queued")
    for batch in chunks(queued, limits.batch_size):
        ids = [outcome.log_id for outcome in batch]
        recorded = repository.dispatch_statuses(ids)
        for outcome in batch:
            if record := recorded.get(outcome.log_id):
                outcome.status = (
                    "fanout_pending" if "fanoutDueAt" in record else record["status"]
                )
                counts = record.get("deliveryCounts", {})
                outcome.failed_deliveries = counts.get("failed", 0) + counts.get("token_invalid", 0)
    phases.delivery += perf_counter() - started
    return outcomes


def _city_targets(city, history, directory):
    latest, previous = history.latest_two(city)
    if latest is None or previous is None or not targeting.risk_rose(previous, latest):
        return []
    users = directory.users_in_city(city)
    return [(target, latest, user) for user in users
            if (target := targeting.evaluate(user, latest, previous)) is not None]


def _enqueue(target, latest, user, repository, now):
    log_id = dispatch_key(target.uid, latest.doc_id, target.category)
    outcome = DispatchOutcome(target.uid, target.city, target.category, "queued", log_id)
    decision = throttle.evaluate(
        repository, uid=target.uid, category=target.category, log_id=log_id, now=now,
    )
    if decision is ThrottleDecision.SKIP_IDEMPOTENT:
        outcome.status = "skipped_idempotent"
    elif decision is ThrottleDecision.SKIP_THROTTLED:
        won = repository.skip_dispatch(log_id, _skip_log_body(target, latest, "skipped_throttled", now))
        outcome.status = "skipped_throttled" if won else "skipped_idempotent"
    else:
        recommendation = recommendation_lookup.lookup(target.category, target.driver)
        title, body = build_inbox_copy(target, recommendation)
        inbox = _alert_body(target, latest, recommendation, title, body, now)
        inbox["pushId"] = uuid4().hex
        no_registrations = user.registrations is not None and not user.registrations
        status = "skipped_no_token" if no_registrations else "queued"
        log = _log_body(target, latest, recommendation, SendResult(status), now)
        won = repository.enqueue_dispatch(log_id, log, inbox, user.registrations, now)
        outcome.status = status if won else "skipped_idempotent"
    return outcome


def _enqueue_safely(item, repository, now):
    try:
        return _enqueue(*item, repository, now)
    except LeaseLost:
        raise
    except Exception as exc:
        target, latest, _ = item
        key = dispatch_key(target.uid, latest.doc_id, target.category)
        logger.error("dispatch_enqueue_error", extra={"eventId": key, "errorType": type(exc).__name__})
        return DispatchOutcome(target.uid, target.city, target.category, "enqueue_failed", key)


def send_registered(
    user: TargetUser, push_ref: str, sender: FcmSender, repository: DispatchRepository,
    *, notification_type: str,
) -> tuple[SendResult, dict[str, int]]:
    """Fan out under one user-level dispatch claim and one inbox document."""
    counts = {status: 0 for status in ("sent", "failed", "token_invalid", "stale", "prune_failed")}
    message_id = None
    for registration in user.registrations or ():
        try:
            if not repository.is_current_registration(registration):
                counts["stale"] += 1
                continue
            result = sender.send(
                token=registration.token, title=PUSH_TITLE, body=PUSH_BODY,
                data={
                    "recipientUid": user.uid, "alertId": push_ref,
                    "notificationType": notification_type,
                },
                still_current=lambda: repository.is_current_registration(registration),
            )
            counts[result.status] += 1
            if result.status == "sent" and message_id is None:
                message_id = result.message_id
        except Exception as exc:
            # SDK errors can include the raw registration token.
            logger.error("notification_delivery_error (%s)", type(exc).__name__)
            counts["failed"] += 1
            continue
        if result.status == "token_invalid":
            try:
                repository.prune_token(registration)
            except Exception as exc:
                logger.error("notification_prune_error (%s)", type(exc).__name__)
                counts["prune_failed"] += 1
    if counts["sent"]:
        return SendResult("sent", message_id), counts
    status = "failed" if counts["failed"] else (
        "token_invalid" if counts["token_invalid"] else "skipped_no_token"
    )
    return SendResult(status), counts


def dispatch_key(uid: str, risk_estimate_id: str, category: str) -> str:
    """The frozen idempotency key (contract §3): derived from the *specific*
    risk estimate so a re-run never re-sends."""
    return f"{uid}__{risk_estimate_id}__{category}"


def _log_body(
    target: Target,
    latest: CityRisk,
    recommendation: Recommendation,
    result: SendResult,
    now: datetime,
) -> dict:
    return {
        "uid": target.uid,
        "city": target.city,
        "category": target.category,
        "riskEstimateId": latest.doc_id,
        "generatedAt": latest.generated_at,
        "previousRiskLevel": target.previous_risk_level,
        "riskLevel": target.risk_level,
        "disease": target.disease,
        "driver": target.driver,
        "modelVersion": latest.model_version,
        "status": result.status,
        "reason": _REASONS.get(result.status, result.status),
        "recommendationId": recommendation.id,
        "fcmMessageId": result.message_id,
        "createdAt": now,
        "throttleWindowEnd": now + THROTTLE_WINDOW,
    }


def _alert_body(
    target: Target,
    latest: CityRisk,
    recommendation: Recommendation,
    title: str,
    body: str,
    now: datetime,
) -> dict:
    return {
        "title": title,
        "body": body,
        "category": target.category,
        "city": target.city,
        "riskLevel": target.risk_level,
        "disease": target.disease,
        "recommendation": {
            "id": recommendation.id,
            "text": recommendation.text,
            "source": recommendation.source,
            "sourceUrl": recommendation.source_url,
        },
        "deepLink": recommendation.deep_link,
        "riskEstimateId": latest.doc_id,
        "createdAt": now,
        "read": False,
        "readAt": None,
    }


def _skip_log_body(
    target: Target, latest: CityRisk, status: str, now: datetime
) -> dict:
    """Audit entry for a suppressed (throttled) dispatch — no send, no inbox."""
    return {
        "uid": target.uid,
        "city": target.city,
        "category": target.category,
        "riskEstimateId": latest.doc_id,
        "generatedAt": latest.generated_at,
        "previousRiskLevel": target.previous_risk_level,
        "riskLevel": target.risk_level,
        "disease": target.disease,
        "driver": target.driver,
        "modelVersion": latest.model_version,
        "status": status,
        "reason": _REASONS.get(status, status),
        "recommendationId": None,
        "fcmMessageId": None,
        "createdAt": now,
        "throttleWindowEnd": now + THROTTLE_WINDOW,
    }


# --- Observability: heartbeat + failure signal (Sprint 5, Prompt 12) --------


def classify_run(outcomes: list[DispatchOutcome], metrics: Counter) -> str:
    """Grade a dispatch run's health for the heartbeat/alert signal.

    Zero sends is healthy after successful targeting. An unread target set,
    failed enqueue, unresolved delivery or failed send affects run health.
    Idempotent, throttled and eligibility-suppressed outcomes are expected.
    """
    if not metrics["targeting_completed"]:
        return observability.STATUS_FAILED
    if outcomes and all(o.status == "enqueue_failed" for o in outcomes):
        return observability.STATUS_FAILED
    if (any(metrics[key] for key in (
        "targeting_failed", "delivery_storage_error", "delivery_undelivered",
        "delivery_retry_scheduled", "delivery_token_invalid", "fanout_retry_failed",
    )) or any(
        o.status in {"failed", "enqueue_failed", "queued", "retry_scheduled", "token_invalid", "fanout_pending"}
        or o.failed_deliveries for o in outcomes
    )):
        return observability.STATUS_DEGRADED
    return observability.STATUS_OK


def run_and_report(
    *,
    history: RiskHistoryProvider,
    directory: UserDirectory,
    sender: FcmSender,
    repository: RiskDispatchRepository,
    heartbeat: observability.HeartbeatSink,
    cities: list[dict],
    now: datetime,
    limits: DeliveryLimits = DeliveryLimits(),
    lease=None,
    pace=None,
) -> tuple[observability.RunReport, list[DispatchOutcome]]:
    """Run the dispatch job and emit its heartbeat + run-summary signal.

    Observability wrapper over :func:`run` (unchanged). A crash emits a ``failed``
    heartbeat and re-raises so the process exits non-zero.
    """
    started_at = datetime.now(timezone.utc)
    phases = DispatchTimings()
    try:
        outcomes = run(
            history=history, directory=directory, sender=sender,
            repository=repository, cities=cities, now=now, limits=limits, timings=phases,
            lease=lease, pace=pace,
        )
    except Exception as exc:
        report = observability.failed_report(
            JOB_NAME, started_at, datetime.now(timezone.utc),
            "lease_lost" if isinstance(exc, LeaseLost) else "job_execution_failed",
        )
        if isinstance(exc, LeaseLost):
            phases.metrics["lease_lost"] += 1
        report.metrics = dict(phases.metrics)
        observability.emit(report, sink=heartbeat, logger=logger)
        raise

    report = observability.RunReport(
        JOB_NAME, classify_run(outcomes, phases.metrics), started_at, datetime.now(timezone.utc),
        counts=observability.count_by_status(outcomes),
        metrics=dict(phases.metrics),
    )
    observability.emit(report, sink=heartbeat, logger=logger)
    return report, outcomes


# --- Firestore seams (service account; lazy firebase imports) ---------------


def _to_iso(value: object) -> str:
    if isinstance(value, str):
        return value
    isoformat = getattr(value, "isoformat", None)
    return isoformat() if callable(isoformat) else str(value)


_REQUIRED_RISK_FIELDS = ("city", "riskLevel", "disease", "generatedAt", "modelVersion")


def _malformed_risk_reason(data: dict) -> str | None:
    """Returns why a `riskEstimates` doc is unusable, or ``None`` if it's fine."""
    missing = [f for f in _REQUIRED_RISK_FIELDS if not data.get(f)]
    return f"missing/empty fields: {', '.join(missing)}" if missing else None


def _to_city_risk(doc) -> CityRisk | None:
    """Parses one `riskEstimates` doc, or ``None`` (logged) if it's malformed.

    Required fields missing/empty used to silently become ``""``, which could
    make a corrupt doc look like a real (and wrong) risk level to
    ``targeting.risk_rose()``. A malformed doc is now treated as absent rather
    than guessed at.
    """
    data = doc.to_dict() or {}
    reason = _malformed_risk_reason(data)
    if reason:
        logger.warning(
            "malformed_risk_estimate_skipped", extra={"doc_id": doc.id, "reason": reason}
        )
        return None
    return CityRisk(
        city=data["city"],
        risk_level=data["riskLevel"],
        disease=data["disease"],
        generated_at=_to_iso(data["generatedAt"]),
        model_version=data["modelVersion"],
        doc_id=doc.id,
    )


class FirestoreRiskHistoryProvider:
    """Reads the two most recent estimates per city (same composite index as the
    Sprint 3 client query)."""

    def __init__(self, db) -> None:
        self._db = db

    def latest_two(self, city: str):
        from firebase_admin import firestore
        from google.cloud.firestore_v1.base_query import FieldFilter

        snapshot = (
            self._db.collection(COLLECTION_RISK)
            .where(filter=FieldFilter("city", "==", city))
            .order_by("generatedAt", direction=firestore.Query.DESCENDING)
            .limit(2)
            .get()
        )
        parsed = [_to_city_risk(doc) for doc in snapshot]
        valid = [risk for risk in parsed if risk is not None]
        latest = valid[0] if valid else None
        previous = valid[1] if len(valid) > 1 else None
        return latest, previous


class FirestoreUserDirectory:
    """Join the existing profile and registration sources in bounded windows."""

    def __init__(
        self, db, limits: DeliveryLimits = DeliveryLimits(), *, defer_registrations=False,
    ) -> None:
        self._db = db
        self._registrations = RegistrationStore(db)
        self._limits = limits
        self._defer_registrations = defer_registrations

    def users_in_city(self, city: str) -> list[TargetUser]:
        users = []
        with ThreadPoolExecutor(max_workers=self._limits.concurrency) as pool:
            for batch in chunks(self._db.collection("users").stream(), self._limits.batch_size):
                users.extend(user for user in pool.map(
                    lambda doc: self._user_in_city(doc, city), batch
                ) if user is not None)
        return users

    def _profile(self, uid):
        profile_snap = (self._db.collection("users").document(uid)
                        .collection("profile").document(uid).get(timeout=5))
        return profile_snap.to_dict() or {}

    @staticmethod
    def _target_user(user_doc, profile, registrations):
        return TargetUser(
            uid=user_doc.id, city=profile.get("city"), conditions=tuple(profile.get("chronicConditions") or []),
            custom_conditions=tuple(profile.get("customConditions") or []),
            registrations=registrations,
            preferences=(user_doc.to_dict() or {}).get("notificationPreferences") or {},
        )

    def _user_in_city(self, user_doc, city):
        profile = self._profile(user_doc.id)
        if profile.get("city") != city:
            return None
        if self._defer_registrations:
            return self._target_user(user_doc, profile, None)
        try:
            registrations = self._registrations.for_user(user_doc.id)
        except Exception as exc:
            logger.warning("risk_registration_lookup_failed (%s)", type(exc).__name__)
            registrations = ()
        return self._target_user(user_doc, profile, registrations)

    def current_user(self, registration):
        uid = registration.uid
        user_doc = self._db.collection("users").document(uid).get(timeout=5)
        if not user_doc.exists:
            return None
        return self._target_user(user_doc, self._profile(uid), (registration,))


# Recheck whether a queued delivery is still valid against the user's current state and the latest city risk.
def eligibility_rejection(event, user, latest, previous):
    if latest is None or previous is None or (
        latest.doc_id,
        latest.risk_level,
        latest.disease,
    ) != (event["riskEstimateId"], event["riskLevel"], event["disease"]):
        return "risk_event_no_longer_current"
    if user is None:
        return "account_no_longer_available"
    if user.city != event["city"]:
        return "recipient_city_changed"
    target = targeting.evaluate(user, latest, previous)
    if target is not None and target.category == event["category"]:
        return None
    if not targeting.risk_rose(previous, latest):
        return "risk_transition_no_longer_valid"
    if not targeting.severity_enabled(latest.risk_level, user.preferences):
        return "recipient_severity_disabled"
    category = event["category"]
    if category not in targeting.user_categories(user.conditions):
        return "recipient_vulnerability_changed"
    if not (user.preferences.get("conditions") or {}).get(category):
        return "recipient_category_disabled"
    return "recipient_target_changed"


class FirestoreDispatchRepository(FirestoreDeliveries):
    """Risk outbox plus the existing weekly report and throttle contracts."""

    def eligibility_rejection(self, row, registration):
        event = self._event(row["eventId"]).get(timeout=5).to_dict()
        if event is None:
            raise ValueError("Delivery event is missing")
        latest, previous = FirestoreRiskHistoryProvider(self._db).latest_two(event["city"])
        user = FirestoreUserDirectory(self._db).current_user(registration)
        return eligibility_rejection(event, user, latest, previous)

    def write_dispatch_log(self, log_id: str, body: dict) -> None:
        self._db.collection(COLLECTION_LOG).document(log_id).set(body)

    def write_user_alert(self, uid: str, alert_id: str, body: dict) -> None:
        (
            self._db.collection(COLLECTION_USER_ALERTS)
            .document(uid)
            .collection("items")
            .document(alert_id)
            .set(body)
        )

    def has_dispatch(self, log_id: str) -> bool:
        return self._db.collection(COLLECTION_LOG).document(log_id).get().exists

    def recently_published(self, uid: str, category: str, since: datetime) -> bool:
        from google.cloud.firestore_v1.base_query import FieldFilter

        # The inbox records publication even when FCM is absent or fails.
        # Its single-field timestamp query can use the existing default index.
        recent = (
            self._db.collection(COLLECTION_USER_ALERTS).document(uid).collection("items")
            .where(filter=FieldFilter("createdAt", ">=", since))
            .get(timeout=5)
        )
        return any((doc.to_dict() or {}).get("category") == category for doc in recent)

    def is_current_registration(self, registration: Registration) -> bool:
        return self._registrations.is_current(registration)

    def prune_token(self, registration: Registration) -> None:
        self._registrations.prune(registration)

    def claim_dispatch(self, log_id: str, now: datetime) -> bool:
        """Atomically create-if-absent the log doc (M7.4 concurrency gate).

        `write_dispatch_log` immediately overwrites this placeholder with the
        real, final body once the send outcome is known — the transaction's
        only job is to guarantee at most one caller ever observes an absent
        doc for a given `log_id`, closing the read-then-much-later-write race
        `has_dispatch` alone cannot close (see docs/dispatch_concurrency.md).
        """
        from firebase_admin import firestore

        doc_ref = self._db.collection(COLLECTION_LOG).document(log_id)

        @firestore.transactional
        def _claim(transaction) -> bool:
            snapshot = doc_ref.get(transaction=transaction)
            if snapshot.exists:
                return False
            transaction.set(doc_ref, {"status": "claimed", "claimedAt": now})
            return True

        return _claim(self._db.transaction())


def init_firestore():
    """Guarded ADC/attached identity or anonymous emulator client; no key required."""
    from app.jobs.firestore_runtime import get_firestore_client

    return get_firestore_client()


def run_delivery_worker(worker, heartbeat, watch_seconds):
    started = utc_now()
    deadline = monotonic() + watch_seconds
    counts = Counter()
    metrics = Counter(due_found=0, claimed=0, oldest_overdue_retry_seconds=0)
    status = observability.STATUS_OK
    error = None
    try:
        while True:
            metrics["oldest_overdue_retry_seconds"] = max(
                metrics["oldest_overdue_retry_seconds"],
                worker.repository.oldest_overdue_retry(worker.clock()),
            )
            worker.drain(
                metrics=metrics,
                outcomes=counts,
                can_take_page=(lambda: monotonic() < deadline) if watch_seconds else None,
            )
            remaining = deadline - monotonic()
            if remaining <= 0:
                break
            sleep(min(2, remaining))
    except LeaseLost:
        metrics["lease_lost"] += 1
        status = observability.STATUS_FAILED
        error = "lease_lost"
    except Exception as exc:
        logger.error("delivery_worker_queue_failed",
                     extra={"errorType": type(exc).__name__})
        metrics["queue_read_failed"] += 1
        status = observability.STATUS_FAILED
        error = "queue_unavailable"
    if status == observability.STATUS_OK and (
        counts["storage_error"] or counts["undelivered"] or counts["token_invalid"]
        or counts["retry_scheduled"] or metrics["fanout_retry_failed"]
    ):
        status = observability.STATUS_DEGRADED
    report = observability.RunReport(
        RETRY_JOB_NAME, status, started, utc_now(),
        counts={key: counts[key] for key in (
            "sent", "retry_scheduled", "undelivered", "suppressed", "token_invalid",
            "stale", "storage_error",
        )},
        metrics=dict(metrics),
        error=error,
    )
    observability.emit(report, sink=heartbeat, logger=logger)
    return report


# --- Entry point ------------------------------------------------------------


def main() -> int:
    from firebase_admin import get_app
    from app.logging_config import configure_logging

    parser = argparse.ArgumentParser(description="Stage risk alerts or process their Firestore outbox")
    parser.add_argument("--deliveries-only", action="store_true")
    parser.add_argument("--watch-seconds", type=int, default=0)
    args = parser.parse_args()
    if not 0 <= args.watch_seconds <= 300 or (args.watch_seconds and not args.deliveries_only):
        parser.error("--watch-seconds requires --deliveries-only and a value between 0 and 300")
    if os.getenv("FIRESTORE_EMULATOR_HOST"):
        parser.error("Live FCM is disabled for Firestore emulator runs. Inject a fake sender in tests.")

    configure_logging(os.getenv("LOG_LEVEL", "INFO"))
    db = init_firestore()
    lease = WorkerLease(db)
    heartbeat = observability.FirestoreHeartbeatSink(db)
    job = RETRY_JOB_NAME if args.deliveries_only else JOB_NAME
    started = utc_now()
    try:
        acquired = lease.acquire()
        if not args.deliveries_only and not acquired:
            # Give a running retry poll time to drain before the regular
            # dispatch misses an entire scheduled risk event.
            deadline = monotonic() + REGULAR_LEASE_WAIT_SECONDS
            while not acquired and monotonic() < deadline:
                sleep(1)
                acquired = lease.acquire()
    except Exception:
        report = observability.failed_report(job, started, utc_now(), "lease_acquisition_failed")
        report.metrics = {"lease_acquisition_failed": 1}
        observability.emit(report, sink=heartbeat, logger=logger)
        raise
    if not acquired:
        # An overlap is logged without replacing the active worker's heartbeat.
        logger.info("risk_dispatch_overlap", extra={"job": job, "status": "skipped_overlap"})
        return 2
    logger.info("risk_dispatch_lease_acquired", extra={"job": job, "generation": lease.generation})
    try:
        return run_with_lease(db, args, lease, heartbeat, get_app)
    finally:
        try:
            lease.release()
        except Exception:
            logger.warning("risk_dispatch_lease_release_failed")


def run_with_lease(db, args, lease, heartbeat, get_app):
    limits = DeliveryLimits.from_env()
    repository = FirestoreDispatchRepository(db, lease)
    from app.jobs.alerting.delivery import Pacer

    pace = Pacer(limits.requests_per_second)

    def before_request():
        lease.check()
        pace()
        lease.check_send_window()

    sender = SingleAttemptFcmSender(get_app(), before_request=before_request)
    try:
        return report_dispatch(db, args, lease, heartbeat, repository, sender, limits)
    finally:
        logger.info("risk_dispatch_sending_window", extra={
            "generation": lease.generation, "requestStarts": pace.total,
            "peakStartsPerSecond": pace.peak, "limitPerSecond": limits.requests_per_second,
        })


def report_dispatch(db, args, lease, heartbeat, repository, sender, limits):
    if args.deliveries_only:
        report = run_delivery_worker(
            DeliveryWorker(repository, sender, limits, lease=lease, pace=lease.check_send_window),
            heartbeat,
            args.watch_seconds,
        )
        return 0 if report.ok else 1

    report, outcomes = run_and_report(
        history=FirestoreRiskHistoryProvider(db),
        directory=FirestoreUserDirectory(db, limits, defer_registrations=True),
        sender=sender,
        repository=repository,
        limits=limits,
        heartbeat=heartbeat,
        lease=lease,
        pace=lease.check_send_window,
        cities=clean.load_cities(),
        now=datetime.now(timezone.utc),
    )

    sent = sum(1 for o in outcomes if o.status == "sent")
    print(f"done: {sent}/{len(outcomes)} alerts sent [{report.status}]")
    return 1 if report.status == observability.STATUS_FAILED else 0


if __name__ == "__main__":
    import sys

    sys.exit(main())
