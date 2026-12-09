import asyncio
import base64
import os
import shutil
import socket
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path
from unittest.mock import Mock

import firebase_admin
import google.auth
import httpx
import pytest
from google.auth.credentials import AnonymousCredentials
from google.oauth2.credentials import Credentials
from uvicorn.middleware.proxy_headers import ProxyHeadersMiddleware
from webauthn.helpers import bytes_to_base64url

from app import admin_api, admin_passkeys
from app.jobs import firestore_runtime
from scripts import prepare_admin_usb_tls


ROOT = Path(__file__).resolve().parents[2]
PROJECT = "foreseeme-83587"
DEBUG_CERT = "12:" * 31 + "12"


@pytest.fixture
def local(monkeypatch, tmp_path):
    from google.auth import _cloud_sdk

    for key in ("GCLOUD_PROJECT", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_QUOTA_PROJECT",
                "FIRESTORE_EMULATOR_HOST", "FIREBASE_AUTH_EMULATOR_HOST", "GOOGLE_APPLICATION_CREDENTIALS"):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("FIREBASE_PROJECT_ID", PROJECT)
    monkeypatch.setenv("FIRESTORE_AUTH_MODE", "adc")
    monkeypatch.setenv("ADMIN_RUNTIME_MODE", "local_evaluation")
    monkeypatch.setenv("ADMIN_PASSKEY_EVALUATION_CERT_SHA256", DEBUG_CERT)
    monkeypatch.setattr(firebase_admin, "_apps", {})
    monkeypatch.setattr(firestore_runtime, "_apps", {})
    adc_file = tmp_path / "application_default_credentials.json"
    adc_file.touch()
    monkeypatch.setattr(_cloud_sdk, "get_application_default_credentials_path", lambda: adc_file)
    adc = Credentials(token=None, quota_project_id=PROJECT)
    monkeypatch.setattr(google.auth, "default", Mock(return_value=(adc, PROJECT)))
    monkeypatch.setattr(admin_api.firestore, "client", Mock())
    yield adc
    for app in list(firebase_admin._apps.values()):
        firebase_admin.delete_app(app)


def test_local_adc_initializes_explicit_project_without_a_signer(local, monkeypatch):
    first_db = admin_api.db_client()
    app = firebase_admin.get_app()
    assert app.project_id == PROJECT
    assert app.options.get("serviceAccountId") is None
    assert app.credential.get_credential() is local
    assert admin_api.db_client() is first_db
    monkeypatch.delenv("ADMIN_RUNTIME_MODE")
    with pytest.raises(ValueError, match="configuration changed"):
        firestore_runtime.get_firestore_client()


@pytest.mark.parametrize(("key", "value", "message"), [
    ("FIREBASE_PROJECT_ID", "unrelated", "explicit FIREBASE_PROJECT_ID"),
    ("FIRESTORE_AUTH_MODE", "attached", "explicit FIREBASE_PROJECT_ID"),
    ("GOOGLE_CLOUD_PROJECT", "unrelated", "Conflicting"),
    ("GOOGLE_CLOUD_QUOTA_PROJECT", "unrelated", "quota project conflicts"),
    ("GOOGLE_APPLICATION_CREDENTIALS", "supplied.json", "gcloud user ADC"),
    ("FIRESTORE_EMULATOR_HOST", "localhost:8080", "emulator modes must match"),
])
def test_local_configuration_fails_before_firestore(local, monkeypatch, key, value, message):
    monkeypatch.setenv(key, value)
    with pytest.raises((ValueError, RuntimeError), match=message):
        admin_api.db_client()
    admin_api.firestore.client.assert_not_called()


def test_local_rejects_paired_emulators(local, monkeypatch):
    monkeypatch.setenv("FIREBASE_AUTH_EMULATOR_HOST", "localhost:9099")
    monkeypatch.setenv("FIRESTORE_EMULATOR_HOST", "localhost:8080")
    with pytest.raises(ValueError, match="neither emulator"):
        firestore_runtime.get_firestore_client()


@pytest.mark.parametrize("kind", ["anonymous", "different_project", "different_quota", "missing"])
def test_local_rejects_bad_adc(local, kind):
    adc, project = {
        "anonymous": (AnonymousCredentials(), PROJECT),
        "different_project": (local, "unrelated"),
        "different_quota": (local.with_quota_project("unrelated"), PROJECT),
        "missing": (local, PROJECT),
    }[kind]
    google.auth.default.return_value = adc, project
    if kind == "missing":
        from google.auth import _cloud_sdk

        _cloud_sdk.get_application_default_credentials_path().unlink()
    with pytest.raises(ValueError, match="ADC|gcloud"):
        admin_api.db_client()
    admin_api.firestore.client.assert_not_called()
    if kind == "missing":
        google.auth.default.assert_not_called()


def test_evaluation_origin_is_exact_and_production_ignores_debug_certificate(local, monkeypatch):
    monkeypatch.setenv("ADMIN_PASSKEY_ANDROID_CERT_SHA256", "34:" * 31 + "34")
    monkeypatch.setenv("ADMIN_PASSKEY_DEV_CERT_SHA256", "56:" * 31 + "56")
    assert admin_passkeys.configuration() == (
        f"{PROJECT}.web.app", "android:apk-key-hash:" + bytes_to_base64url(bytes([0x12] * 32)),
    )
    monkeypatch.delenv("ADMIN_RUNTIME_MODE")
    monkeypatch.delenv("ADMIN_PASSKEY_ANDROID_CERT_SHA256")
    monkeypatch.setenv("FIRESTORE_AUTH_MODE", "wif")
    monkeypatch.setenv("ADMIN_PASSKEY_RP_ID", f"{PROJECT}.web.app")
    with pytest.raises(admin_passkeys.PasskeyError, match="passkeys_unavailable"):
        admin_passkeys.configuration()


@pytest.mark.parametrize(("peer", "headers", "status"), [
    ("127.0.0.1", {}, 400),
    ("127.0.0.1", {"X-Forwarded-Proto": "http"}, 400),
    ("127.0.0.1", {"X-Forwarded-Proto": "https, http"}, 400),
    ("127.0.0.1", {"Forwarded": "proto=https"}, 400),
    ("127.0.0.1", {"X-Forwarded-Proto": "https"}, 200),
    ("192.0.2.4", {"X-Forwarded-Proto": "https", "X-Forwarded-For": "127.0.0.1"}, 400),
])
def test_only_trusted_https_metadata_passes_transport(local, peer, headers, status):
    proxy = ProxyHeadersMiddleware(admin_api.app, trusted_hosts="127.0.0.1")

    async def check():
        transport = httpx.ASGITransport(app=proxy, client=(peer, 12345))
        async with httpx.AsyncClient(transport=transport, base_url="http://api.test") as client:
            response = await client.get("/healthz", headers=headers)
            assert response.status_code == status
            if status == 200:
                assert response.json() == {"status": "ok"}
                assert (await client.post("/v1/passkeys/status", headers=headers)).status_code == 401
                for path in ("/docs", "/redoc", "/openapi.json"):
                    assert (await client.get(path, headers=headers)).status_code == 404
            else:
                assert response.json() == {"detail": {"code": "https_required"}}

    asyncio.run(check())


def test_uvicorn_evaluation_listener_is_loopback_only():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        try:
            route.connect(("192.0.2.1", 9))
        except OSError:
            pytest.skip("No non-loopback interface for the direct-connection check")
        external = route.getsockname()[0]
    if external.startswith("127."):
        pytest.skip("No non-loopback interface for the direct-connection check")
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        port = reserved.getsockname()[1]
    env = {**os.environ, "ADMIN_RUNTIME_MODE": "local_evaluation"}
    process = subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "app.admin_api:app", "--host", "127.0.0.1",
         "--port", str(port), "--proxy-headers", "--forwarded-allow-ips", "127.0.0.1",
         "--no-access-log"],
        cwd=ROOT / "backend", env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline and process.poll() is None:
            with socket.socket() as client:
                client.settimeout(0.3)
                if client.connect_ex(("127.0.0.1", port)) == 0:
                    break
            time.sleep(0.1)
        else:
            pytest.fail("Uvicorn loopback listener did not start")
        with pytest.raises(OSError):
            socket.create_connection((external, port), timeout=1).close()
    finally:
        process.terminate()
        process.wait(timeout=10)


def test_powershell_url_and_loopback_configuration():
    shell = shutil.which("powershell") or shutil.which("pwsh")
    if not shell:
        pytest.skip("PowerShell is unavailable")
    script = """
        $ErrorActionPreference = 'Stop'
        . ./scripts/admin_evaluation_common.ps1
        if ($AdminEvaluationLoopback -ne '127.0.0.1' -or $AdminEvaluationPort -ne 8000) { exit 1 }
        if ((Get-AdminEvaluationApiUrl 'HTTPS://Eval-Host.trycloudflare.com/') -cne
            'https://eval-host.trycloudflare.com') { exit 2 }
        foreach ($url in @(
            'http://eval.trycloudflare.com', 'https://trycloudflare.com',
            'https://wrongtrycloudflare.com', 'https://eval.trycloudflare.com.example.org',
            'https://a.b.trycloudflare.com', 'https://user@eval.trycloudflare.com',
            'https://eval.trycloudflare.com:443', 'https://eval.trycloudflare.com/path',
            'https://eval.trycloudflare.com?x=1', 'https://eval.trycloudflare.com#fragment',
            'https://-eval.trycloudflare.com', 'https://eval.trycloudflare.com.'
        )) {
            try { $null = Get-AdminEvaluationApiUrl $url } catch { continue }
            throw "Accepted invalid URL: $url"
        }
        exit 0
    """
    result = subprocess.run(
        [shell, "-NoProfile", "-NonInteractive", "-EncodedCommand",
         base64.b64encode(script.encode("utf-16-le")).decode("ascii")], cwd=ROOT,
        capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.parametrize("executable", ["powershell", "pwsh"])
def test_usb_clock_preflight_reads_error_response_date_and_rejects_bad_clock(executable):
    shell = shutil.which(executable)
    if not shell:
        pytest.skip(f"{executable} is unavailable")
    script = """
        $ErrorActionPreference = 'Stop'
        . ./scripts/admin_evaluation_common.ps1

        function Invoke-WebRequest {
            $exception = [System.InvalidOperationException]::new('HTTP 404')
            if ($PSVersionTable.PSEdition -eq 'Core') {
                $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
                if ($null -ne $script:firebaseDate) { $response.Headers.Date = $script:firebaseDate }
            } else {
                $headers = [System.Net.WebHeaderCollection]::new()
                if ($null -ne $script:firebaseDate) { $headers['Date'] = $script:firebaseDate.ToString('r') }
                $response = [pscustomobject]@{ Headers = $headers }
            }
            Add-Member -InputObject $exception -NotePropertyName Response -NotePropertyValue $response
            throw $exception
        }

        $script:firebaseDate = [DateTimeOffset]::UtcNow
        Assert-AdminEvaluationClock
        $script:firebaseDate = $script:firebaseDate.AddMinutes(-2)
        try {
            Assert-AdminEvaluationClock
            throw 'Accepted a skewed clock.'
        } catch {
            if ($_.Exception.Message -notlike 'Synchronize the Windows clock*') { throw }
        }
        $script:firebaseDate = $null
        try {
            Assert-AdminEvaluationClock
            throw 'Accepted a missing Date.'
        } catch {
            if ($_.Exception.Message -ne 'Firebase did not provide a clock reference.') { throw }
        }
        exit 0
    """
    result = subprocess.run(
        [shell, "-NoProfile", "-NonInteractive", "-EncodedCommand",
         base64.b64encode(script.encode("utf-16-le")).decode("ascii")], cwd=ROOT,
        capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 0, result.stdout + result.stderr


def test_usb_tls_preparation_preserves_existing_identity_and_rejects_expired_or_incomplete_pair(
        tmp_path, monkeypatch):
    prepare_admin_usb_tls.prepare(tmp_path)
    certificate = tmp_path / "cert.pem"
    original = certificate.read_bytes()
    prepare_admin_usb_tls.prepare(tmp_path)
    assert certificate.read_bytes() == original

    class FutureClock(datetime):
        @classmethod
        def now(cls, tz=None):
            return datetime.now(tz) + timedelta(days=366)

    monkeypatch.setattr(prepare_admin_usb_tls, "datetime", FutureClock)
    with pytest.raises(SystemExit, match="outside its validity period"):
        prepare_admin_usb_tls.prepare(tmp_path)

    (tmp_path / "key.pem").unlink()
    with pytest.raises(SystemExit, match="Incomplete USB TLS identity"):
        prepare_admin_usb_tls.prepare(tmp_path)
    assert certificate.read_bytes() == original
