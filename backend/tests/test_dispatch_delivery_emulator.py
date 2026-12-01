import os
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from uuid import uuid4

import pytest

from app.jobs.alerting.delivery import COLLECTION, DeliveryLimits, DeliveryWorker
from app.jobs.alerting.messaging import SendResult
from app.jobs.alerting.worker_lease import LeaseLost, WorkerLease
from app.jobs.dispatch_alerts import FirestoreDispatchRepository
from app.jobs.publish_system_update import AUDIT, publish, withdraw
from app.notification_registrations import COLLECTION as REGISTRATIONS
from app.notification_registrations import Registration, registration_id
from test_dispatch_delivery import Clock, Sender, transient


@pytest.fixture
def firestore():
    host = os.getenv("FIRESTORE_EMULATOR_HOST", "")
    if not host.startswith(("127.0.0.1:", "localhost:")):
        pytest.skip("Requires a local Firestore emulator")
    from google.auth.credentials import AnonymousCredentials
    from google.cloud.firestore import Client

    client = Client(project="demo-foreseeme", credentials=AnonymousCredentials())
    try:
        yield client
    finally:
        client.close()


def test_worker_lease_recovery_and_fence(firestore, monkeypatch):
    from app.jobs.alerting import worker_lease

    monkeypatch.setattr(worker_lease, "LEASE_ID", f"fixture-{uuid4().hex}")
    first, second = WorkerLease(firestore), WorkerLease(firestore)
    try:
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert sum(pool.map(lambda owner: owner.acquire(), (first, second))) == 1
        if second.generation is not None:
            first, second = second, first
        assert first.generation == 1
        assert not second.acquire()
        expired = first.ref.get().read_time - timedelta(seconds=1)
        first.ref.update({"expiresAt": expired})
        assert second.acquire()
        assert second.generation == 2
        with pytest.raises(LeaseLost):
            FirestoreDispatchRepository(firestore, first).claim_delivery("missing", expired)
        first.release()
        assert first.ref.get().get("generation") == 2

        second._renew_at = 0
        def fail_renew(_):
            raise TimeoutError("emulated lease renewal failure")
        monkeypatch.setattr(second, "_change", fail_renew)
        with pytest.raises(LeaseLost, match="renew"):
            second.check()
        with pytest.raises(LeaseLost):
            second.check_send_window()
        assert not WorkerLease(firestore).acquire()
    finally:
        first.ref.delete()


def test_approved_system_update_publish_and_withdraw(firestore):
    from google.api_core.exceptions import AlreadyExists

    publication = uuid4().hex
    recipient = uuid4().hex
    item = (firestore.collection("userAlerts").document(recipient)
            .collection("items").document(f"system-update:{publication}"))
    audit = firestore.collection(AUDIT).document(publication)
    data = {"title": "Staging notice", "body": "Staging verification notice.",
            "route": "/resources", "uids": [recipient], "approval": "fixture"}
    try:
        with pytest.raises(ValueError, match="route"):
            publish(firestore, publication, {**data, "route": "https://example.com"})
        assert not audit.get().exists
        publish(firestore, publication, data)
        row = item.get().to_dict()
        assert row["createdAt"] == audit.get().get("publishedAt")
        assert row["category"] == "system_update" and row["read"] is False
        with pytest.raises(AlreadyExists):
            publish(firestore, publication, data)
        item.update({"read": True})
        withdraw(firestore, publication)
        timestamp = audit.get().get("withdrawnAt")
        withdraw(firestore, publication)
        assert audit.get().get("withdrawnAt") == timestamp
        assert not item.get().exists
    finally:
        item.delete()
        audit.delete()


@pytest.mark.parametrize("change", [
    None, "owner", "generation", "revoked", "category", "severity", "city",
    "condition", "risk",
])
def test_durable_registration_claim_and_inbox(firestore, change):
    uid = uuid4().hex
    event_id = f"{uid}__estimate__respiratory"
    city = f"fixture-{uid}"
    token = f"fixture-{uid}"
    clock = Clock()
    registration = Registration(uid, token, 25, "first")
    token_ref = firestore.collection(REGISTRATIONS).document(registration_id(token))
    token_ref.set({"uid": uid, "token": token, "authTime": 25, "generation": "first"})
    user_ref = firestore.collection("users").document(uid)
    profile_ref = user_ref.collection("profile").document(uid)
    cutoff = firestore.collection("sessionRevocations").document(uid)
    user_ref.set({"notificationPreferences": {
        "highRiskAlerts": True, "conditions": {"respiratory": True},
    }})
    profile_ref.set({"city": city, "chronicConditions": ["Asthma"]})
    risk_refs = [firestore.collection("riskEstimates").document(f"{uid}-{i}") for i in range(2)]
    for i, ref in enumerate(risk_refs):
        ref.set(dict(city=city, riskLevel=["Medium", "High"][i], disease="Smog",
                     modelVersion="fixture", generatedAt=clock() + timedelta(seconds=i)))
    repo = FirestoreDispatchRepository(firestore)
    log = {
        "uid": uid,
        "category": "respiratory",
        "city": city,
        "riskLevel": "High",
        "disease": "Smog",
        "riskEstimateId": risk_refs[-1].id,
        "createdAt": clock(),
        "status": "queued",
    }
    inbox = {"title": "Fixture", "read": False, "pushId": f"push-{uid}"}
    event_ref = firestore.collection("alertDispatchLog").document(event_id)
    inbox_ref = (
        firestore.collection("userAlerts")
        .document(uid)
        .collection("items")
        .document(event_id)
    )
    key = None
    try:
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(
                pool.map(
                    lambda _: repo.enqueue_dispatch(
                        event_id, log, inbox, [registration], clock()
                    ),
                    range(2),
                )
            )
        assert sum(results) == 1
        assert inbox_ref.get().exists
        (key,) = repo.due_deliveries(clock(), 20)
        initial = Sender(lambda *_: transient())
        limits = DeliveryLimits(batch_size=4, concurrency=2)
        assert DeliveryWorker(
            repo, initial, limits, clock=clock, pace=lambda: None
        ).drain() == {
            "retry_scheduled": 1,
        }
        inbox_ref.update({"read": True})
        if change == "owner":
            token_ref.update({"uid": "other", "authTime": 26, "generation": "second"})
        elif change == "generation":
            token_ref.update({"generation": "second"})
        elif change == "revoked":
            cutoff.set({"throughAuthTime": 25})
        elif change == "category":
            user_ref.update({"notificationPreferences.conditions.respiratory": False})
        elif change == "severity":
            user_ref.update({"notificationPreferences.highRiskAlerts": False})
        elif change == "city":
            profile_ref.update({"city": "other city"})
        elif change == "condition":
            profile_ref.update({"chronicConditions": []})
        elif change == "risk":
            risk_refs[-1].update({"riskLevel": "Low"})
        clock.advance(59)
        assert not FirestoreDispatchRepository(firestore).due_deliveries(clock(), 20)
        assert repo.oldest_overdue_retry(clock() + timedelta(seconds=6)) == 5
        clock.advance(1)
        sender = Sender(lambda *_: SendResult("sent", "test-response"))

        def run_fresh_worker():
            new_repo = FirestoreDispatchRepository(firestore)
            return DeliveryWorker(
                new_repo, sender, limits, clock=clock, pace=lambda: None
            ).drain()

        with ThreadPoolExecutor(max_workers=3) as pool:
            outcomes = list(pool.map(lambda _: run_fresh_worker(), range(3)))
        expected = "suppressed" if change else "sent"
        assert sum(result[expected] for result in outcomes) == 1
        assert sender.calls[token] == (0 if change else 1)
        delivery = firestore.collection(COLLECTION).document(key).get().to_dict()
        assert delivery["attempts"] == 2 and delivery["state"] == expected
        assert "token" not in delivery and "dueAt" not in delivery
        assert "pendingRetryAt" not in delivery
        if change:
            assert not inbox_ref.get().exists
            assert delivery["retryResult"]["classification"] == {
                "owner": "registration_no_longer_current",
                "generation": "registration_no_longer_current",
                "revoked": "registration_no_longer_current",
                "category": "recipient_category_disabled",
                "severity": "recipient_severity_disabled",
                "city": "recipient_city_changed",
                "condition": "recipient_vulnerability_changed",
                "risk": "risk_event_no_longer_current",
            }[change]
        else:
            assert inbox_ref.get().to_dict() == {**inbox, "read": True}
        event = event_ref.get().to_dict()
        assert event["status"] == expected
        assert event["riskEstimateId"] == log["riskEstimateId"]
    finally:
        if key:
            firestore.collection(COLLECTION).document(key).delete()
        event_ref.delete()
        inbox_ref.delete()
        token_ref.delete()
        user_ref.delete()
        profile_ref.delete()
        cutoff.delete()
        for ref in risk_refs:
            ref.delete()


def test_worker_heartbeat_replaces_stale_failure_counts(firestore):
    from app.jobs.observability import FirestoreHeartbeatSink, RunReport

    job = f"dispatch-test-{uuid4().hex}"
    ref = firestore.collection("jobHeartbeats").document(job)
    sink = FirestoreHeartbeatSink(firestore)
    start = Clock()()
    first = RunReport(job, "degraded", start, start, {"undelivered": 1},
                      metrics={"queue_read_failed": 1, "claimed": 1})
    later = start + timedelta(seconds=5)
    next_report = RunReport(job, "ok", later, later, {"sent": 1}, metrics={"claimed": 1})
    try:
        sink.write_heartbeat(job, first.to_document())
        sink.write_heartbeat(job, next_report.to_document())
        actual = ref.get().to_dict()
        assert actual["counts"] == {"sent": 1}
        assert actual["metrics"] == {"claimed": 1}
    finally:
        ref.delete()
