"""Guard compute-risk's Firebase app/client against configuration changes.

Only apps initialized here have known endpoint/credential provenance. Unknown
default apps must be removed by their owner or used in a separate process.
"""

import os
from pathlib import Path
from threading import RLock

_lock = RLock()
_apps = {}  # id -> (app, configuration, credential); retain app to avoid id reuse.
EVALUATION_PROJECT = "foreseeme-83587"


def evaluation_adc():
    """Resolve only the gcloud ADC user login, with the evaluation quota project."""
    from google.auth import _cloud_sdk, default
    from google.oauth2.credentials import Credentials

    if os.getenv("GOOGLE_APPLICATION_CREDENTIALS"):
        raise ValueError("Local evaluation requires gcloud user ADC; unset GOOGLE_APPLICATION_CREDENTIALS")
    if not Path(_cloud_sdk.get_application_default_credentials_path()).is_file():
        raise ValueError("Local evaluation needs a gcloud ADC login")
    if os.getenv("GOOGLE_CLOUD_QUOTA_PROJECT") not in (None, EVALUATION_PROJECT):
        raise ValueError("Local evaluation ADC quota project conflicts with the Firebase project")
    resolved, detected_project = default()
    if not isinstance(resolved, Credentials):
        raise ValueError("Local evaluation ADC must be a gcloud user login")
    if detected_project not in (None, EVALUATION_PROJECT):
        raise ValueError("ADC project conflicts with the Firebase project")
    if resolved.quota_project_id != EVALUATION_PROJECT:
        raise ValueError("Set the ADC quota project to foreseeme-83587")
    return resolved


def _file_signature(path):
    if not path:
        return None
    resolved = Path(path).expanduser().resolve()
    try:
        stat = resolved.stat()
        return (str(resolved), stat.st_mtime_ns, stat.st_size)
    except FileNotFoundError:
        return (str(resolved), None, None)


def _configuration():
    projects = {os.getenv(key) for key in
                ("FIREBASE_PROJECT_ID", "GCLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT")
                if os.getenv(key)}
    if len(projects) > 1:
        raise ValueError("Conflicting Firebase/Google Cloud project settings")
    emulator = os.getenv("FIRESTORE_EMULATOR_HOST") or None
    project = next(iter(projects), None) or ("demo-foreseeme" if emulator else None)
    mode = os.getenv("FIRESTORE_AUTH_MODE", "adc")
    if mode not in {"adc", "attached", "emulator", "wif"}:
        raise ValueError("Invalid FIRESTORE_AUTH_MODE")
    local = os.getenv("ADMIN_RUNTIME_MODE") == "local_evaluation"
    if local:
        if mode != "adc" or os.getenv("FIREBASE_PROJECT_ID") != EVALUATION_PROJECT:
            raise ValueError("Local evaluation requires explicit FIREBASE_PROJECT_ID=foreseeme-83587 and FIRESTORE_AUTH_MODE=adc")
        if emulator or os.getenv("FIREBASE_AUTH_EMULATOR_HOST") or os.getenv("GOOGLE_APPLICATION_CREDENTIALS"):
            raise ValueError("Local evaluation requires gcloud user ADC and neither emulator")
    if mode == "attached" and (not project or emulator or os.getenv("GOOGLE_APPLICATION_CREDENTIALS")):
        raise ValueError("Attached identity requires explicit project and no emulator or credential file")
    if mode == "emulator" and not emulator:
        raise ValueError("Emulator authentication requires FIRESTORE_EMULATOR_HOST")
    if mode == "wif" and (not project or emulator or not all(os.getenv(name) for name in (
        "GOOGLE_APPLICATION_CREDENTIALS", "GCP_WORKLOAD_IDENTITY_PROVIDER", "GCP_SERVICE_ACCOUNT_EMAIL",
    ))):
        raise ValueError("WIF requires Render ADC, project, provider and service account")
    if emulator:
        return (project, emulator, None)
    # Inspect metadata only, never read or log credential contents.
    from google.auth import _cloud_sdk

    identity = (
        mode,
        _file_signature(os.getenv("GOOGLE_APPLICATION_CREDENTIALS")),
        _file_signature(_cloud_sdk.get_application_default_credentials_path()),
        os.getenv("GOOGLE_CLOUD_QUOTA_PROJECT"),
        os.getenv("GCP_WORKLOAD_IDENTITY_PROVIDER") if mode == "wif" else None,
        os.getenv("GCP_SERVICE_ACCOUNT_EMAIL") if mode == "wif" else None,
        local,
    )
    return (project, None, identity)


def get_firestore_client():
    """Return a compatible client or fail before any Firestore operation."""
    import firebase_admin
    from firebase_admin import credentials, firestore

    with _lock:
        config = _configuration()
        project, emulator, identity = config
        try:
            app = firebase_admin.get_app()
        except ValueError:
            if emulator:
                class EmulatorCredential(credentials.Base):
                    def get_credential(self):
                        from google.auth.credentials import AnonymousCredentials

                        return AnonymousCredentials()

                credential = EmulatorCredential()
            else:
                credential = credentials.ApplicationDefault()
            options = {"projectId": project} if project else {}
            local = identity[-1] if identity else False
            if local:
                credential = evaluation_adc()
                options["httpTimeout"] = 10
            elif identity and identity[0] == "wif":
                from google.auth.external_account import Credentials as ExternalAccountCredentials

                resolved = credential.get_credential()
                provider, signer = identity[-3:-1]
                if (not isinstance(resolved, ExternalAccountCredentials)
                        or resolved.service_account_email != signer
                        or resolved.info.get("audience") != f"//iam.googleapis.com/{provider}"):
                    raise ValueError("ADC must be the configured Render WIF impersonation credential")
            app = firebase_admin.initialize_app(
                credential, options=options or None,
            )
            # Resolve ADC and construct the client before registering safe reuse.
            try:
                db = firestore.client(app=app)
            except Exception:
                if local:
                    firebase_admin.delete_app(app)
                raise
            _apps[id(app)] = (app, config, app.credential)
            return db
        record = _apps.get(id(app))
        if record is None:
            raise ValueError("Firebase default app has unknown Firestore configuration; use a fresh process")
        if project and app.project_id != project:
            raise ValueError("Existing Firebase default app does not match configured project")
        if record[1] != config or record[2] is not app.credential:
            raise ValueError("Firebase endpoint or credential configuration changed; use a fresh process")
        return firestore.client(app=app)
