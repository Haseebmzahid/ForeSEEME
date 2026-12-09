"""FCM send seam for the dispatch engine (Sprint 4, Prompt 2).

Wraps firebase-admin messaging behind a small protocol so the engine is testable
with a fake. Classifies each send as ``sent`` / ``token_invalid`` / ``failed``;
**token pruning is Prompt 3** (this only surfaces the ``token_invalid`` status).
The notification text is built from the targeting result + the cited
recommendation — no medical text is generated here.
"""

from __future__ import annotations

import logging
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from threading import local
from typing import Callable, Protocol

from app.jobs.alerting.recommendation_lookup import Recommendation
from app.jobs.alerting.targeting import Target

logger = logging.getLogger("foreseeme.jobs.alerting.messaging")


@dataclass(frozen=True)
class SendResult:
    status: str  # "sent" | "token_invalid" | "failed"
    message_id: str | None = None
    error: str | None = None
    retryable: bool = False
    retry_after: timedelta | None = None


# Human noun phrase per driver, for a calm title.
_DRIVER_PHRASE: dict[str, str] = {
    "Air quality": "Air quality",
    "Heat": "Heat",
    "Respiratory": "Respiratory risk",
    "Vector-borne": "Risk",
}


PUSH_DISCLAIMER = "Health awareness only — not a medical diagnosis."
PUSH_TITLE = "ForeSeeMe update"
PUSH_BODY = f"{PUSH_DISCLAIMER} Open ForeSeeMe to view your updates."

def with_push_disclaimer(body: str) -> str:
    if body == PUSH_DISCLAIMER or body.startswith(f"{PUSH_DISCLAIMER} "):
        return body
    return f"{PUSH_DISCLAIMER} {body}"


def build_inbox_copy(target: Target, recommendation: Recommendation) -> tuple[str, str]:
    """Build the personalized copy for the authenticated inbox."""
    phrase = _DRIVER_PHRASE.get(target.driver, "Risk")
    title = f"{phrase} rising in {target.city}"
    body = with_push_disclaimer(
        f"{target.risk_level} {target.disease} risk. {recommendation.text}"
    )
    return title, body


class FcmSender(Protocol):
    def send(
        self, *, token: str, title: str, body: str, data: dict[str, str],
        still_current: Callable[[], bool] | None = None,
    ) -> SendResult: ...


class FirebaseAdminFcmSender:
    """Production sender using firebase-admin (Admin SDK). Imported lazily so the
    API service never needs firebase-admin.

    Retries a bounded number of times, with backoff, on a transient (non-token)
    send failure before classifying it terminal (``failed``). This matters
    because a ``failed`` outcome still writes the audit log keyed by the
    estimate's idempotency key — a later run would never retry it on its own —
    so the only chance to recover from a transient FCM/network blip is within
    this call. Token-related failures are never retried: a dead token stays
    dead regardless of how many times you resend to it, and Prompt 3's token
    pruning should run immediately rather than waste retries on it.
    """

    def __init__(
        self,
        *,
        max_retries: int = 2,
        backoff_seconds: float = 0.5,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self._max_retries = max_retries
        self._backoff_seconds = backoff_seconds
        self._sleep = sleep

    def send(
        self, *, token: str, title: str, body: str, data: dict[str, str],
        still_current: Callable[[], bool] | None = None,
    ) -> SendResult:
        from firebase_admin import exceptions, messaging

        message = messaging.Message(
            token=token,
            notification=messaging.Notification(title=title, body=with_push_disclaimer(body)),
            data={k: str(v) for k, v in data.items()},
        )

        attempt = 0
        while True:
            if attempt and still_current is not None and not still_current():
                return SendResult(status="stale")
            try:
                message_id = messaging.send(message)
                return SendResult(status="sent", message_id=message_id)
            except messaging.UnregisteredError:
                return SendResult(status="token_invalid", error="unregistered")
            except Exception as exc:  # noqa: BLE001 — classify any other failure
                if isinstance(exc, exceptions.InvalidArgumentError):
                    message_text = str(exc).lower()
                    if "registration token" in message_text and (
                        "invalid" in message_text or "not a valid" in message_text
                    ):
                        return SendResult(status="token_invalid", error="invalid_token")
                if attempt >= self._max_retries:
                    return SendResult(status="failed", error=type(exc).__name__)
                logger.warning(
                    "fcm_send_retry",
                    extra={"attempt": attempt + 1, "max_retries": self._max_retries,
                           "error": type(exc).__name__},
                )
                self._sleep(self._backoff_seconds * (2**attempt))
                attempt += 1


def retry_after(value: str | None, now: datetime) -> timedelta | None:
    if not value:
        return None
    try:
        value = value.strip()
        if value.isascii() and value.isdecimal():
            return timedelta(seconds=int(value))
        date = parsedate_to_datetime(value)
        if date.tzinfo is None:
            return None
        return max(timedelta(), date - now)
    except (ValueError, TypeError, OverflowError):
        return None


def classify_response(response, now: datetime) -> SendResult:
    try:
        payload = response.json()
    except ValueError:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}
    status = response.status_code
    if status == 200:
        message_id = payload.get("name")
        if isinstance(message_id, str) and message_id:
            return SendResult("sent", message_id)
        return SendResult("failed", error="ambiguous_success_response", retryable=True)

    error = payload.get("error")
    if not isinstance(error, dict):
        error = {}
    details = error.get("details")
    code = next((
        detail.get("errorCode") for detail in (details if isinstance(details, list) else [])
        if isinstance(detail, dict)
        and detail.get("@type") == "type.googleapis.com/google.firebase.fcm.v1.FcmError"
    ), None)
    if code == "UNREGISTERED":
        return SendResult("token_invalid", error="unregistered")
    if status == 400 and (code == "INVALID_ARGUMENT" or error.get("status") == "INVALID_ARGUMENT"):
        # INVALID_ARGUMENT also covers malformed messages. Prune only on the
        # provider's explicit registration-token diagnostic.
        message = str(error.get("message", "")).lower()
        if "registration token" in message and ("invalid" in message or "not a valid" in message):
            return SendResult("token_invalid", error="invalid_token")
        return SendResult("failed", error="invalid_argument")
    transient = {408: "timeout", 429: "quota_exceeded", 500: "internal",
                 502: "bad_gateway", 503: "unavailable", 504: "gateway_timeout"}
    if status in transient:
        return SendResult("failed", error=transient[status], retryable=True,
                          retry_after=retry_after(response.headers.get("Retry-After"), now))
    return SendResult("failed", error=f"http_{status}")


class SingleAttemptFcmSender:
    """Public HTTP v1 using Admin credentials and a no-retry HTTP transport.

    The pinned Admin messaging client silently retries 500/503 and socket
    errors. Risk alerts need exactly one application-controlled POST per
    reserved attempt. Weekly reports keep their existing SDK sender.
    """

    def __init__(self, app, *, clock=lambda: datetime.now(timezone.utc), before_request=None):
        self._url = f"https://fcm.googleapis.com/v1/projects/{app.project_id}/messages:send"
        self._credentials = app.credential.get_credential()
        self._local = local()
        self._clock = clock
        self._before_request = before_request

    def _session(self):
        from google.auth.transport.requests import AuthorizedSession
        from requests.adapters import HTTPAdapter

        if not hasattr(self._local, "session"):
            before_request = self._before_request

            class FcmTransport(HTTPAdapter):
                def send(self, request, **kwargs):
                    if before_request is not None:
                        before_request()
                    return super().send(request, **kwargs)

            session = AuthorizedSession(
                self._credentials, max_refresh_attempts=0, refresh_timeout=5,
            )
            session.mount("https://", FcmTransport(max_retries=0))
            self._local.session = session
        return self._local.session

    def send(self, *, token, title, body, data, still_current=None):
        from google.auth.exceptions import TransportError
        from requests import exceptions as request_errors

        # Capable clients present the Firestore item through their local ledger.
        message = {"token": token, "data": data}
        if data.get("riskSync") != "1":
            message["notification"] = {"title": title, "body": with_push_disclaimer(body)}
        try:
            response = self._session().post(
                self._url,
                json={"message": message},
                timeout=(3, 10), allow_redirects=False,
            )
        except request_errors.Timeout:
            return SendResult("failed", error="timeout", retryable=True)
        except (request_errors.ConnectionError, TransportError):
            return SendResult("failed", error="connection", retryable=True)
        return classify_response(response, self._clock())
