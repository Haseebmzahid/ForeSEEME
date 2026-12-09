from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from threading import Lock
from time import perf_counter, sleep
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from requests import Response

from app.jobs import dispatch_alerts as job
from app.jobs.alerting.delivery import DeliveryLimits, DeliveryWorker, LEASE
from app.jobs.alerting.messaging import (
    PUSH_BODY,
    PUSH_TITLE,
    SendResult,
    SingleAttemptFcmSender,
    classify_response,
    retry_after,
    with_push_disclaimer,
)
from app.notification_registrations import Registration, registration_id
from test_dispatch_alerts import (
    CITIES,
    NOW,
    FakeDirectory,
    FakeHistory,
    FakeRepository,
    _city,
    _user,
)


class Clock:
    value = NOW

    def __call__(self):
        return self.value

    def advance(self, seconds):
        self.value += timedelta(seconds=seconds)


class Sender:
    def __init__(self, decide, latency=0):
        self.decide = decide
        self.latency = latency
        self.calls = Counter()
        self.active = self.peak = 0
        self.lock = Lock()

    def send(self, *, token, title, body, data):
        with self.lock:
            self.calls[token] += 1
            attempt = self.calls[token]
            self.active += 1
            self.peak = max(self.active, self.peak)
        try:
            if self.latency:
                sleep(self.latency)
            return self.decide(token, data, attempt)
        finally:
            with self.lock:
                self.active -= 1


def dispatch(repo, sender, clock, users, **kwargs):
    return job.run(
        history=FakeHistory({"Lahore": (_city("High"), _city("Medium"))}),
        directory=FakeDirectory({"Lahore": users}),
        repository=repo,
        sender=sender,
        cities=CITIES,
        now=NOW,
        clock=clock,
        **kwargs,
    )


def transient(delay=None):
    return SendResult("failed", error="unavailable", retryable=True, retry_after=delay)


def test_pending_retry_survives_recreation_and_only_one_worker_claims_it():
    clock = Clock()
    repo = FakeRepository()
    sender = Sender(
        lambda token, data, n: transient() if n == 1 else SendResult("sent", "retry")
    )
    outcomes = dispatch(
        repo, sender, clock, [_user("alice", ["Asthma"])], pace=lambda: None
    )
    key, row = next(iter(repo.deliveries.items()))
    assert outcomes[0].status == "retry_scheduled"
    assert row["initialResult"]["classification"] == "unavailable"
    assert row["retryAt"] == NOW + timedelta(seconds=60)
    assert "token" not in row and row["registrationId"] == registration_id("tok-1")
    inbox = repo.alerts.copy()
    limits = DeliveryLimits(batch_size=1, concurrency=1)

    def worker():
        return DeliveryWorker(
            repo, sender, limits, clock=clock, pace=lambda: None
        ).drain()

    clock.advance(59)
    assert not worker()
    clock.advance(1)
    with ThreadPoolExecutor(max_workers=4) as pool:
        assert (
            sum(counts["sent"] for counts in pool.map(lambda _: worker(), range(4)))
            == 1
        )
    assert not worker()
    assert sender.calls == {"tok-1": 2}
    assert repo.deliveries[key]["retryClaimedAt"] == clock()
    assert repo.deliveries[key]["retryResult"]["messageId"] == "retry"
    assert repo.logs[row["eventId"]]["status"] == "sent"
    assert repo.alerts == inbox


def test_retry_after_and_second_failure_are_audited():
    clock = Clock()
    repo = FakeRepository()
    sender = Sender(lambda *_: transient(timedelta(seconds=180)))
    dispatch(repo, sender, clock, [_user("alice", ["Asthma"])], pace=lambda: None)
    worker = DeliveryWorker(
        repo, sender, DeliveryLimits(), clock=clock, pace=lambda: None
    )
    clock.advance(179)
    assert not worker.drain()
    clock.advance(1)
    assert worker.drain()["undelivered"] == 1
    row = next(iter(repo.deliveries.values()))
    assert row["undelivered"] is True
    assert (
        row["initialResult"]["classification"]
        == row["retryResult"]["classification"]
        == "unavailable"
    )
    assert repo.logs[row["eventId"]]["deliveryCounts"]["failed"] == 1
    assert len(repo.alerts) == 1
    clock.advance(500)
    assert not worker.drain()


def test_expired_reservations_recover_without_a_third_fcm_attempt():
    clock = Clock()
    repo = FakeRepository()
    user = _user("alice", ["Asthma"])
    job._enqueue(
        job.targeting.evaluate(user, _city("High"), _city("Medium")),
        _city("High"),
        user,
        repo,
        NOW,
    )
    key = next(iter(repo.deliveries))
    repo.claim_delivery(
        key, clock()
    )  # initial worker exits before recording the response
    clock.advance(LEASE.total_seconds())
    assert repo.claim_delivery(key, clock())["state"] == "retry_scheduled"
    clock.advance(60)
    abandoned = repo.claim_delivery(key, clock())
    assert abandoned["state"] == "retry_claimed" and abandoned["attempts"] == 1
    clock.advance(LEASE.total_seconds())
    recovered = repo.claim_delivery(key, clock())
    assert repo.start_retry(key, abandoned["retryLeaseId"], clock()) is None
    assert repo.start_retry(key, recovered["retryLeaseId"], clock())["attempts"] == 2
    clock.advance(LEASE.total_seconds())
    assert repo.claim_delivery(key, clock())["state"] == "undelivered"
    assert repo.finish_delivery(key, 2, SendResult("sent", "late"), clock()) is None
    assert repo.deliveries[key]["retryResult"]["classification"] == "worker_interrupted"
    assert repo.deliveries[key]["attempts"] == 2
    assert not repo.due_deliveries(clock(), 1)


def test_pending_retry_refuses_new_registration_generation():
    clock = Clock()
    repo = FakeRepository()
    sender = Sender(lambda *_: transient())
    dispatch(repo, sender, clock, [_user("alice", ["Asthma"])], pace=lambda: None)
    repo.registrations[("alice", registration_id("tok-1"))] = Registration(
        "alice", "tok-1", 2, "new"
    )
    clock.advance(60)
    assert (
        DeliveryWorker(
            repo, sender, DeliveryLimits(), clock=clock, pace=lambda: None
        ).drain()["suppressed"]
        == 1
    )
    assert sender.calls == {"tok-1": 1}


@pytest.mark.parametrize("change,reason", [
    ("category", "recipient_category_disabled"),
    ("severity", "recipient_severity_disabled"),
    ("city", "recipient_city_changed"),
    ("condition", "recipient_vulnerability_changed"),
    ("risk", "risk_event_no_longer_current"),
])
def test_initial_send_rechecks_current_target_after_enqueue(change, reason):
    from dataclasses import replace

    clock = Clock()
    original = _user("u1", ["Asthma"])
    latest = _city("High")
    previous = _city("Medium")
    current = original
    current_risk = latest
    if change == "category":
        current = replace(original, preferences={**original.preferences, "conditions": {}})
    elif change == "severity":
        current = replace(original, preferences={**original.preferences, "highRiskAlerts": False})
    elif change == "city":
        current = replace(original, city="Karachi")
    elif change == "condition":
        current = replace(original, conditions=())
    else:
        current_risk = replace(latest, doc_id="superseding-risk")
    repo = FakeRepository()
    repo.eligibility_rejection = lambda row, _: job.eligibility_rejection(
        repo.logs[row["eventId"]], current, current_risk, previous
    )
    sender = Sender(lambda *_: SendResult("sent", "message"))
    outcomes = dispatch(repo, sender, clock, [original])
    assert [x.status for x in outcomes] == ["suppressed"]
    assert not sender.calls
    (delivery,) = repo.deliveries.values()
    assert delivery["attempts"] == 1 and delivery["dueAt"] is None
    assert delivery["initialResult"]["classification"] == reason


def test_batch_transport_failure_preserves_every_recipient():
    clock = Clock()
    repo = FakeRepository()

    def fail(*_):
        raise ConnectionError("test transport unavailable")

    sender = Sender(fail)
    users = [_user(f"u{i}", ["Asthma"], token=f"token-{i}") for i in range(15)]
    outcomes = dispatch(
        repo, sender, clock, users, limits=DeliveryLimits(4, 2), pace=lambda: None
    )
    assert len(outcomes) == len(repo.deliveries) == len(sender.calls) == 15
    assert {row["state"] for row in repo.deliveries.values()} == {"retry_scheduled"}
    assert {row["retryAt"] for row in repo.deliveries.values()} == {
        NOW + timedelta(seconds=60)
    }


@pytest.mark.parametrize(
    ("status", "error", "retry", "result"),
    [
        (503, None, True, "failed"),
        (429, None, True, "failed"),
        (500, None, True, "failed"),
        (400, "INVALID_ARGUMENT", False, "failed"),
        (404, "UNREGISTERED", False, "token_invalid"),
        (404, None, False, "failed"),
        (403, "SENDER_ID_MISMATCH", False, "failed"),
    ],
)
def test_fcm_failure_classification(status, error, retry, result):
    import json

    response = Response()
    response.status_code = status
    response.headers["Retry-After"] = "90"
    response._content = json.dumps(
        {
            "error": {
                "details": [
                    {
                        "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                        "errorCode": error,
                    }
                ]
            }
        }
    ).encode()
    decision = classify_response(response, NOW)
    assert decision.status == result and decision.retryable == retry
    assert decision.retry_after == (timedelta(seconds=90) if retry else None)


def test_retry_after_http_date_and_malformed_header():
    assert retry_after("Tue, 30 Jun 2026 12:02:00 GMT", NOW) == timedelta(seconds=120)
    assert retry_after("yesterday", NOW) is None
    assert retry_after("-10", NOW) is None


@pytest.mark.parametrize("risk_sync", [False, True])
def test_http_sender_disables_hidden_retries_and_preserves_payload(monkeypatch, risk_sync):
    transport = Mock()
    session_factory = Mock(return_value=transport)
    monkeypatch.setattr(
        "google.auth.transport.requests.AuthorizedSession", session_factory
    )
    credentials = object()
    app = SimpleNamespace(
        project_id="demo-foreseeme",
        credential=Mock(get_credential=Mock(return_value=credentials)),
    )
    response = Response()
    response.status_code = 503
    response._content = b"{}"
    transport.post.return_value = response
    sender = SingleAttemptFcmSender(app, clock=Clock())
    data = {"recipientUid": "u1", "alertId": "opaque"}
    if risk_sync:
        data["riskSync"] = "1"

    result = sender.send(token="synthetic", title=PUSH_TITLE, body=PUSH_BODY, data=data)

    assert result.error == "unavailable" and result.retryable
    session_factory.assert_called_once_with(
        credentials, max_refresh_attempts=0, refresh_timeout=5
    )
    assert transport.mount.call_args.args[1].max_retries.total == 0
    payload = {"token": "synthetic", "data": data}
    if not risk_sync:
        payload["notification"] = {
            "title": PUSH_TITLE, "body": with_push_disclaimer(PUSH_BODY),
        }
    transport.post.assert_called_once_with(
        "https://fcm.googleapis.com/v1/projects/demo-foreseeme/messages:send",
        json={"message": payload},
        timeout=(3, 10),
        allow_redirects=False,
    )


class MeasuredRepository(FakeRepository):
    def __init__(self):
        super().__init__()
        self.page_sizes = []
        self.claim_seconds = 0

    def due_deliveries(self, now, limit):
        ids = super().due_deliveries(now, limit)
        self.page_sizes.append(len(ids))
        return ids

    def claim_delivery(self, key, now):
        started = perf_counter()
        row = super().claim_delivery(key, now)
        with self.delivery_lock:
            self.claim_seconds += perf_counter() - started
        return row


@pytest.mark.parametrize(
    "latency", [0, 0.025], ids=["deterministic", "simulated-network"]
)
def test_10000_recipient_dispatch(latency):
    clock = Clock()
    repo = MeasuredRepository()
    limits = DeliveryLimits()
    expected = 10_000
    users = [_user(f"u{i}", ["Asthma"], token=str(i)) for i in range(expected)]
    users.append(_user("excluded", ["Unmapped"], token="excluded"))

    def decide(token, data, attempt):
        index = int(token)
        assert data["recipientUid"] == f"u{token}"
        inbox = repo.alerts[
            (
                f"u{token}",
                job.dispatch_key(f"u{token}", _city("High").doc_id, "respiratory"),
            )
        ]
        assert data["alertId"] == inbox["pushId"]
        if index % 200 == 0 and (attempt == 1 or index % 400 == 0):
            return transient()
        if index % 200 == 1:
            return SendResult("token_invalid", error="unregistered")
        if index % 200 == 2:
            return SendResult("failed", error="invalid_argument")
        return SendResult("sent", f"message-{token}")

    sender = Sender(decide, latency)
    phases = job.DispatchTimings()
    started = perf_counter()
    outcomes = dispatch(
        repo,
        sender,
        clock,
        users,
        timings=phases,
        limits=limits,
        pace=None if latency else lambda: None,
    )
    elapsed = perf_counter() - started
    print(
        f"10k latency={latency:.3f}s targeting={phases.targeting:.3f}s "
        f"enqueue={phases.enqueue:.3f}s delivery={phases.delivery:.3f}s "
        f"claim_thread_sum={repo.claim_seconds:.3f}s total={elapsed:.3f}s peak={sender.peak}"
    )
    assert elapsed < 300
    assert len(outcomes) == len(repo.deliveries) == len(repo.alerts) == expected
    assert sender.calls == {str(i): 1 for i in range(expected)}
    assert max(repo.page_sizes) == limits.batch_size
    assert 1 <= sender.peak <= limits.concurrency
    assert Counter(row["state"] for row in repo.deliveries.values()) == {
        "sent": 9850,
        "retry_scheduled": 50,
        "token_invalid": 50,
        "undelivered": 50,
    }
    assert len(repo.pruned) == 50
    clock.advance(60)
    result = DeliveryWorker(
        repo, sender, limits, clock=clock, pace=lambda: None
    ).drain()
    assert result == {"sent": 25, "undelivered": 25}
    assert sender.calls == {str(i): 2 if i % 200 == 0 else 1 for i in range(expected)}
    assert all(
        repo.logs[row["eventId"]]["deliveryCounts"]["failed"] == 1
        for row in repo.deliveries.values()
        if row["state"] == "undelivered"
    )
