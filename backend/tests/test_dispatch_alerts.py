"""Dispatch engine tests (Sprint 4, Prompt 2) with fakes for every seam.

Asserts: an asthma user in a city transitioning into High smog risk gets ONE
personalized, cited alert; a non-matching / disabled user gets none; steady risk
sends nothing; every send attempt is audited; a successful send writes the inbox
doc; a token-invalid send is audited and retains the inbox doc.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

import pytest

from delivery_fakes import MemoryDeliveries
from app.notification_registrations import Registration
from app.jobs import dispatch_alerts as job
from app.jobs.alerting.messaging import SendResult
from app.jobs.alerting.targeting import CityRisk, TargetUser

NOW = datetime(2026, 6, 30, 12, 0, tzinfo=timezone.utc)
CITIES = [{"name": "Lahore"}]

_PREFS_ALL = {
    "highRiskAlerts": True,
    "mediumRiskAlerts": True,
    "lowRiskUpdates": False,
    "conditions": {"respiratory": True, "cardiovascular": True},
}


def _city(level: str, disease: str = "Smog") -> CityRisk:
    return CityRisk(
        city="Lahore",
        risk_level=level,
        disease=disease,
        generated_at="2026-06-30T00:00:00.000Z",
        model_version="rf-1.0.0",
        doc_id="Lahore_2026-06-30",
    )


def _user(uid: str, conditions, prefs=None, token="tok-1") -> TargetUser:
    return TargetUser(
        uid=uid,
        city="Lahore",
        conditions=tuple(conditions),
        registrations=(Registration(uid, token, 1, "test"),) if token else (),
        preferences=prefs if prefs is not None else _PREFS_ALL,
    )


class FakeHistory:
    def __init__(self, mapping):
        self._m = mapping

    def latest_two(self, city):
        return self._m.get(city, (None, None))


class FakeDirectory:
    def __init__(self, mapping):
        self._m = mapping

    def users_in_city(self, city):
        return self._m.get(city, [])


@dataclass
class FakeSender:
    result: SendResult = field(default_factory=lambda: SendResult("sent", message_id="m1"))
    sends: list = field(default_factory=list)

    def send(self, *, token, title, body, data, still_current=None):
        self.sends.append({"token": token, "title": title, "body": body, "data": data})
        return self.result


class FakeRepository(MemoryDeliveries):
    """In-memory ledger that reads its own logs (realistic throttle/idempotency)."""

    def __init__(self):
        super().__init__()
        self.logs: dict[str, dict] = {}
        self.alerts: dict[tuple[str, str], dict] = {}
        self.pruned: list[str] = []

    def write_dispatch_log(self, log_id, body):
        self.logs[log_id] = body

    def write_user_alert(self, uid, alert_id, body):
        self.alerts[(uid, alert_id)] = body

    def has_dispatch(self, log_id):
        return log_id in self.logs

    def is_current_registration(self, registration):
        return registration.uid not in self.pruned

    def prune_token(self, registration):
        self.pruned.append(registration.uid)

    def claim_dispatch(self, log_id, now):
        if log_id in self.logs:
            return False
        self.logs[log_id] = {"status": "claimed", "claimedAt": now}
        return True


def _run(history, directory, sender=None, repository=None):
    sender = sender or FakeSender()
    repository = repository or FakeRepository()
    outcomes = job.run(
        history=history,
        directory=directory,
        sender=sender,
        repository=repository,
        cities=CITIES,
        now=NOW,
    )
    return outcomes, sender, repository


def test_asthma_user_gets_one_cited_alert() -> None:
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory(
        {"Lahore": [_user("u1", ["Asthma"]), _user("u2", ["None"])]}
    )

    outcomes, sender, repo = _run(history, directory)

    # exactly one attempt, for the asthma user
    assert len(outcomes) == 1
    assert outcomes[0].uid == "u1"
    assert outcomes[0].status == "sent"
    assert len(sender.sends) == 1

    log_id = "u1__Lahore_2026-06-30__respiratory"
    assert outcomes[0].log_id == log_id
    assert log_id in repo.logs

    log = repo.logs[log_id]
    assert log["status"] == "sent"
    assert log["category"] == "respiratory"
    assert log["previousRiskLevel"] == "Medium"
    assert log["riskLevel"] == "High"
    assert log["recommendationId"] == "rec-resp-air"
    assert log["fcmMessageId"] == "m1"
    assert log["throttleWindowEnd"] > log["createdAt"]

    # inbox doc written on success, with the cited recommendation
    alert = repo.alerts[("u1", log_id)]
    assert alert["read"] is False
    assert alert["recommendation"]["id"] == "rec-resp-air"
    assert alert["recommendation"]["sourceUrl"].startswith("https://")
    assert alert["deepLink"] == "/resources"


def test_transition_fans_out_with_neutral_copy_and_one_private_inbox():
    from dataclasses import replace
    from app.jobs.alerting.messaging import PUSH_BODY, PUSH_TITLE

    user = replace(_user("u1", ["Asthma"]), registrations=(
        Registration("u1", "device-one", 1, "g1"),
        Registration("u1", "device-two", 1, "g2", risk_sync=True),
    ))
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    outcomes, sender, repo = _run(history, FakeDirectory({"Lahore": [user]}))

    assert len(outcomes) == len(repo.logs) == len(repo.alerts) == 1
    assert len(sender.sends) == 2
    alert = next(iter(repo.alerts.values()))
    for send in sender.sends:
        assert send["title"] == PUSH_TITLE
        assert send["body"] == PUSH_BODY
        expected = {
            "recipientUid": user.uid, "alertId": alert["pushId"],
            "notificationType": "risk_alert",
        }
        if send["token"] == "device-two":
            expected["riskSync"] = "1"
        assert send["data"] == expected
    assert "Lahore" in alert["title"]
    assert "High Smog" in alert["body"]


def test_disabled_category_user_receives_nothing() -> None:
    prefs = dict(_PREFS_ALL, conditions={"respiratory": False, "cardiovascular": True})
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"], prefs)]})

    outcomes, sender, repo = _run(history, directory)

    assert outcomes == []
    assert sender.sends == []
    assert repo.logs == {}


def test_steady_risk_sends_nothing() -> None:
    history = FakeHistory({"Lahore": (_city("High"), _city("High"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})

    outcomes, sender, _ = _run(history, directory)

    assert outcomes == []
    assert sender.sends == []


def test_token_invalid_is_audited_and_preserves_inbox() -> None:
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})
    sender = FakeSender(result=SendResult("token_invalid", error="unregistered"))

    outcomes, sender, repo = _run(history, directory, sender=sender)

    assert outcomes[0].status == "token_invalid"
    log_id = "u1__Lahore_2026-06-30__respiratory"
    assert repo.logs[log_id]["status"] == "token_invalid"
    assert ("u1", log_id) in repo.alerts  # inbox persists on final failure
    assert repo.pruned == ["u1"]  # token hygiene: dead token removed


def test_insufficient_history_skips_city() -> None:
    history = FakeHistory({"Lahore": (_city("High"), None)})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})

    outcomes, sender, _ = _run(history, directory)

    assert outcomes == []
    assert sender.sends == []


def test_dispatch_key_is_derived_from_the_estimate() -> None:
    assert (
        job.dispatch_key("u1", "Lahore_2026-06-30", "respiratory")
        == "u1__Lahore_2026-06-30__respiratory"
    )


def test_rerun_same_estimate_sends_nothing_new() -> None:
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})
    sender = FakeSender()
    repo = FakeRepository()

    def _go(now):
        return job.run(
            history=history,
            directory=directory,
            sender=sender,
            repository=repo,
            cities=CITIES,
            now=now,
        )

    first = _go(NOW)
    second = _go(NOW)  # identical estimate

    assert first[0].status == "sent"
    assert second[0].status == "skipped_idempotent"
    assert len(sender.sends) == 1  # zero duplicate sends on re-run
    assert len(repo.alerts) == 1  # one inbox doc total


@pytest.mark.parametrize("token,status", [
    ("tok-1", "sent"), (None, "skipped_no_token"), ("tok-1", "failed"),
])
def test_second_event_within_24h_is_throttled(token, status) -> None:
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"], token=token)]})
    sender = FakeSender(SendResult("failed" if status == "failed" else "sent"))
    repo = FakeRepository()

    # First qualifying event.
    first = job.run(
        history=FakeHistory({"Lahore": (_city("High"), _city("Medium"))}),
        directory=directory,
        sender=sender,
        repository=repo,
        cities=CITIES,
        now=NOW,
    )

    assert first[0].status == status
    assert repo.alerts[("u1", first[0].log_id)]["riskEstimateId"] == _city("High").doc_id
    assert repo.logs[first[0].log_id]["status"] == status

    # A second, DIFFERENT estimate ~1h later (new key, but within 24h).
    later = CityRisk(
        city="Lahore",
        risk_level="High",
        disease="Smog",
        generated_at="2026-07-01T00:00:00.000Z",
        model_version="rf-1.0.0",
        doc_id="Lahore_2026-07-01",
    )
    outcomes = job.run(
        history=FakeHistory({"Lahore": (later, _city("Medium"))}),
        directory=directory,
        sender=sender,
        repository=repo,
        cities=CITIES,
        now=NOW + timedelta(hours=1),
    )

    assert outcomes[0].status == "skipped_throttled"
    assert len(sender.sends) == int(token is not None)
    assert len(repo.alerts) == 1
    assert repo.logs["u1__Lahore_2026-07-01__respiratory"]["status"] == "skipped_throttled"


# --- Malformed riskEstimates docs (M7.3): skipped, not silently defaulted ----


class _FakeDoc:
    """Minimal stand-in for a Firestore DocumentSnapshot."""

    def __init__(self, doc_id: str, data: dict):
        self.id = doc_id
        self._data = data

    def to_dict(self):
        return self._data


_VALID_RISK_DATA = {
    "city": "Lahore",
    "riskLevel": "High",
    "disease": "Smog",
    "generatedAt": "2026-06-30T00:00:00.000Z",
    "modelVersion": "rf-1.0.0",
}


def test_malformed_risk_reason_none_for_complete_doc() -> None:
    assert job._malformed_risk_reason(_VALID_RISK_DATA) is None


def test_malformed_risk_reason_reports_missing_fields() -> None:
    reason = job._malformed_risk_reason({"city": "Lahore", "riskLevel": "", "disease": "Smog"})
    assert reason is not None
    assert "riskLevel" in reason
    assert "generatedAt" in reason
    assert "modelVersion" in reason


def test_to_city_risk_parses_a_valid_doc() -> None:
    risk = job._to_city_risk(_FakeDoc("Lahore_2026-06-30", _VALID_RISK_DATA))
    assert risk is not None
    assert risk.city == "Lahore"
    assert risk.risk_level == "High"
    assert risk.doc_id == "Lahore_2026-06-30"


def test_to_city_risk_skips_a_malformed_doc_instead_of_defaulting() -> None:
    # riskLevel missing entirely — used to silently become "".
    incomplete = dict(_VALID_RISK_DATA)
    del incomplete["riskLevel"]

    risk = job._to_city_risk(_FakeDoc("Lahore_2026-06-30", incomplete))

    assert risk is None  # not a CityRisk with riskLevel=""


# --- Concurrency gate (M7.4): two overlapping runs must never both send -----


def test_claim_dispatch_only_the_first_caller_wins() -> None:
    """Contract check on the fake itself: a second claim on the same log_id
    (simulating a concurrent run reaching the gate microseconds later) must
    fail, matching the atomic create-if-absent semantics
    `FirestoreDispatchRepository.claim_dispatch` implements via a real
    Firestore transaction."""
    repo = FakeRepository()
    log_id = "u1__Lahore_2026-06-30__respiratory"

    assert repo.claim_dispatch(log_id, NOW) is True
    assert repo.claim_dispatch(log_id, NOW) is False  # already claimed


def test_a_pre_claimed_estimate_is_never_sent_to() -> None:
    """Simulates the exact race the audit flagged: run A claims `log_id`
    first (e.g. it is already mid-send when run B starts). Run B must treat
    this identically to an idempotent skip — no FCM call, no duplicate
    write — even though run B's own `has_dispatch` pre-check would have
    raced run A's write under the old (non-atomic) implementation."""
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})
    sender = FakeSender()
    repo = FakeRepository()

    log_id = "u1__Lahore_2026-06-30__respiratory"
    assert repo.claim_dispatch(log_id, NOW) is True  # run A "arrives first"

    outcomes, sender, repo = _run(history, directory, sender=sender, repository=repo)

    assert outcomes[0].status == "skipped_idempotent"
    assert sender.sends == []  # run B never called FCM


class _CrashingSender:
    """An FcmSender whose send() raises, simulating an unexpected failure
    (the real FirebaseAdminFcmSender never raises — see M7.3 — but the
    Protocol doesn't forbid it, and the claim must still be finalized)."""

    def send(self, *, token, title, body, data, still_current=None):
        raise RuntimeError("boom")


def test_send_crash_finalizes_the_claim_instead_of_leaving_it_stuck() -> None:
    history = FakeHistory({"Lahore": (_city("High"), _city("Medium"))})
    directory = FakeDirectory({"Lahore": [_user("u1", ["Asthma"])]})
    repo = FakeRepository()

    outcomes, _, repo = _run(history, directory, sender=_CrashingSender(), repository=repo)

    log_id = "u1__Lahore_2026-06-30__respiratory"
    assert outcomes[0].status == "failed"
    assert repo.logs[log_id]["status"] == "failed"  # not stuck at "claimed"
    assert repo.logs[log_id]["deliveryCounts"]["failed"] == 1
    assert "boom" not in str(repo.logs[log_id])

    # A later run must not treat the crashed attempt as retryable/reclaimable.
    second = job.run(
        history=history, directory=directory, sender=FakeSender(),
        repository=repo, cities=CITIES, now=NOW,
    )
    assert second[0].status == "skipped_idempotent"
