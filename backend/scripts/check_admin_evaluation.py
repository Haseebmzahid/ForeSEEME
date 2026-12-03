"""Read-only ForeSeeMe local evaluation checks using the runtime's user ADC."""

import os
from uuid import uuid4

import firebase_admin
from firebase_admin import auth, firestore
from google.auth.exceptions import GoogleAuthError
from google.auth.transport.requests import AuthorizedSession
from requests import RequestException

from app.admin_passkeys import PasskeyError, configuration
from app.jobs.firestore_runtime import (
    EVALUATION_PROJECT, evaluation_adc,
)


def error_reason(response):
    try:
        error = response.json().get("error", {})
        reasons = [item.get("reason") for item in error.get("details", []) + error.get("errors", [])]
    except (ValueError, AttributeError, TypeError):
        reasons = []
    for reason in (
        "BILLING_DISABLED", "SERVICE_DISABLED", "ACCESS_TOKEN_SCOPE_INSUFFICIENT",
        "USER_PROJECT_DENIED", "accessNotConfigured",
    ):
        if reason in reasons:
            return f"HTTP {response.status_code}, {reason}"
    return f"HTTP {response.status_code}"


def main():
    project = EVALUATION_PROJECT
    if (os.getenv("FIREBASE_PROJECT_ID") != project
            or os.getenv("FIRESTORE_AUTH_MODE") != "adc"
            or os.getenv("ADMIN_RUNTIME_MODE") != "local_evaluation"
            or any(os.getenv(name) for name in ("FIRESTORE_EMULATOR_HOST", "FIREBASE_AUTH_EMULATOR_HOST"))
            or any(os.getenv(name) not in (None, project) for name in ("GCLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT"))):
        print("FAIL Local mode requires explicit foreseeme-83587, adc, local_evaluation and no emulators or project conflicts.")
        return 1
    try:
        adc = evaluation_adc()
    except ValueError as exc:
        print(f"FAIL ADC configuration: {exc}")
        return 1
    except GoogleAuthError:
        print("FAIL ADC could not load. Run gcloud auth application-default login.")
        return 1

    probe_uid = f"evaluation-preflight-{uuid4().hex}"
    failures = 0

    def fail(message, *, required=True):
        nonlocal failures
        print(f"{'FAIL' if required else 'UNVERIFIED'} {message}")
        failures += int(required)

    with AuthorizedSession(adc, refresh_timeout=10) as session:
        def request(label, url, *, payload=None, required=True):
            try:
                response = session.request(
                    "GET" if payload is None else "POST", url,
                    json=payload, timeout=10, allow_redirects=False,
                )
                if not response.ok or response.is_redirect:
                    fail(f"{label}: {error_reason(response)}", required=required)
                    return None
                return response.json()
            except (GoogleAuthError, RequestException, ValueError):
                fail(f"{label}: authenticated request failed", required=required)
                return None

        # Userinfo is an identity endpoint, so omit the project quota header for this call.
        email = None
        try:
            with AuthorizedSession(adc.with_quota_project(None), refresh_timeout=10) as identity_session:
                response = identity_session.get(
                    "https://www.googleapis.com/oauth2/v2/userinfo", timeout=10, allow_redirects=False,
                )
            if response.status_code == 200 and response.json().get("verified_email") is True:
                email = response.json().get("email")
            if email:
                print(f"OK ADC user: {email}")
            else:
                fail(f"ADC verified user identity (userinfo.email scope): {error_reason(response)}")
        except (GoogleAuthError, RequestException, ValueError):
            fail("ADC user identity could not be verified. Check the gcloud ADC login and userinfo.email scope.")

        firebase = request(
            "Firebase project (firebase.projects.get)",
            f"https://firebase.googleapis.com/v1beta1/projects/{project}",
        )
        if firebase and firebase.get("projectId") == project:
            print(f"OK Firebase project: {project}")
        else:
            fail(f"Could not verify the Firebase project is {project}.")

    app = firebase_admin.initialize_app(adc, {"projectId": project, "httpTimeout": 10}, name="evaluation-preflight")
    try:
        try:
            firestore.client(app=app).collection("adminPasskeyAccounts").document(probe_uid).get(retry=None, timeout=10)
            print("OK Firestore read (datastore.entities.get).")
        except Exception as exc:
            fail(f"Firestore read (datastore.entities.get): {type(exc).__name__}")
        try:
            auth.get_user(probe_uid, app=app)
            print("OK Firebase Auth Admin lookup (firebaseauth.users.get).")
        except auth.UserNotFoundError:
            print("OK Firebase Auth Admin lookup (firebaseauth.users.get), probe UID absent as expected.")
        except Exception as exc:
            response = getattr(exc, "http_response", None)
            detail = error_reason(response) if response is not None else type(exc).__name__
            fail(f"Firebase Auth Admin lookup (firebaseauth.users.get): {detail}. Check Desktop OAuth ADC and the Auth permission.")
    finally:
        firebase_admin.delete_app(app)

    try:
        configuration()
        print("OK Evaluation-only Android origin is configured.")
    except PasskeyError:
        fail("Set ADMIN_PASSKEY_EVALUATION_CERT_SHA256 from the verified debug APK.")

    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
