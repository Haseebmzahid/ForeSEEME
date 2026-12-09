# ForeSeeMe local admin passkey evaluation

## USB setup for in-person evaluations

Use Windows PowerShell 5.1 or PowerShell 7 on the evaluation PC and a
USB-debugging Android device.
After configuring Google user ADC as described below, build, install and start
the USB evaluator configuration from the repository root.

```powershell
.\scripts\start_admin_usb_evaluation.ps1 -Build
```

The APK uses the fixed `https://127.0.0.1:8766` address through ADB reverse.
The debug APK trusts the public certificate generated on the evaluation PC.
Keep the paired private key under `%LOCALAPPDATA%\ForeSeeMe\usb-evaluation`.
The backend listens only on Windows loopback. Firebase Auth, the live admin
claim, Android's passkey ceremony and the backend session checks still apply.
The same Android signing certificate and passkey domain are used, so the
existing enrolled passkey can be verified without enrollment again.

Before a later demo, connect the phone and start the API from the repository
root. Use the same Python environment that passed Firebase preflight.

```powershell
$python = Join-Path $env:USERPROFILE '.venvs\foreseeme-py312\Scripts\python.exe'
.\scripts\start_admin_usb_evaluation.ps1 -Python $python
```

Keep the API window open, the PC awake and online, and the phone connected by
USB. Wait for `Uvicorn running on https://127.0.0.1:8766`. Installation alone
does not start an administrator session. In a second terminal at the repository
root, check the live API, ADB forwarding, and the installed APK.

```powershell
$python = Join-Path $env:USERPROFILE '.venvs\foreseeme-py312\Scripts\python.exe'
.\scripts\start_admin_usb_evaluation.ps1 -Check -Python $python
```

In ForeSeeMe, open **Profile → Administrator passkeys → Verify passkey** and
complete the Android prompt. Open **Admin Panel** and confirm the dashboard
loads. A successful `-Check` validates the transport and anonymous rejection.
The phone's passkey prompt completes administrator verification. If the API
stops or the USB route drops, restore the connection, run the launcher and
`-Check` again, then verify the existing passkey when prompted.

Use `-BuildOnly` to prepare the APK before the phone is connected, then
`-Install` when running with the phone to install that prepared APK. Before first setup in a new checkout, prepare the local Digital Asset Links
file described below. Use this USB procedure for the in-person demo. The Quick Tunnel below is available
for remote development tests.

Running plain `flutter run` can replace the installed evaluator APK with a
development build that has no evaluator URL or certificate. Restore the
prepared APK with `-Install`, then run `-Check` in a second terminal.

## Quick Tunnel setup for remote development

This Windows workflow uses Firebase Spark project `foreseeme-83587`, a loopback FastAPI process and a free Cloudflare Quick Tunnel. It requires no paid infrastructure, domain, payment method, Render service or Cloud Run service. Stop if a prerequisite asks for billing or payment details. Keep service-account private keys out of this workflow.

Each Android application session binds to a random handle stored only in memory on the device and hashed in a single Uvicorn worker. An assertion elevates only its handle for five minutes. Restarting the API invalidates every handle. Privileged reads and writes use the API and verify current Firebase administrator status each time.

The Quick Tunnel URL is public. Firebase and WebAuthn still authorize requests. The tunnel transports HTTPS to the Windows host, where Uvicorn trusts Cloudflare's forwarded protocol only on a connection from `127.0.0.1`. Keep the service bound to that address and run the API and tunnel in separate foreground PowerShell windows. Keep FastAPI docs disabled and keep raw tokens, enrollment codes and account data out of shared logs.

## 1. Check tools and configure ADC

Use an activated Python environment with [backend requirements](../backend/requirements.txt), Flutter with Android SDK build tools, `adb`, the Google Cloud CLI and `cloudflared` on PATH. Use the [official Windows cloudflared download](https://developers.cloudflare.com/tunnel/downloads/). Quick Tunnels require no Cloudflare account or interactive Access login.

```powershell
python --version
python -m pip install -r .\backend\requirements.txt
gcloud version
cloudflared --version
flutter doctor
gcloud auth application-default login
gcloud auth application-default set-quota-project foreseeme-83587
```

In the API window set these process environment variables. Use an existing enabled signer verified in this project. Use the fingerprint verified from the evaluation APK. If you build on another machine, verify its APK and update the evaluation fingerprint and local association together.

```powershell
$env:FIREBASE_PROJECT_ID = 'foreseeme-83587'
$env:FIRESTORE_AUTH_MODE = 'adc'
$env:ADMIN_RUNTIME_MODE = 'local_evaluation'
$env:ADMIN_PASSKEY_EVALUATION_CERT_SHA256 = Read-Host 'Verified evaluation APK certificate SHA-256'
.\scripts\check_admin_evaluation_prerequisites.ps1
```

Use a clean PowerShell window. The runtime loads the gcloud user ADC with the project quota setting. Preflight checks identity, project, a Firestore read, and a Firebase Auth UID lookup. These checks create no Firebase records. Administrative writes require existing Firebase permissions.


## 2. Start the API and tunnel

From the repository root, with the same environment as the successful preflight, run the API in the first window:

```powershell
.\scripts\start_admin_api_local.ps1
```

The launcher runs `python -m uvicorn app.admin_api:app --host 127.0.0.1 --port 8000 --workers 1 --proxy-headers --forwarded-allow-ips 127.0.0.1 --no-access-log` from `backend`. A direct `curl.exe -i http://127.0.0.1:8000/healthz` must return HTTP 400. From the repository root in the second window, run:

```powershell
.\scripts\start_admin_quick_tunnel.ps1
```

This starts `cloudflared tunnel --url http://127.0.0.1:8000`. Copy the generated HTTPS URL from its output. In a third window from the repository root, validate transport and build:

```powershell
$apiUrl = Read-Host 'Paste the HTTPS Quick Tunnel URL'
curl.exe -i "$apiUrl/healthz"
curl.exe -i -X POST "$apiUrl/v1/passkeys/status"
.\scripts\build_admin_evaluation_apk.ps1 -ApiUrl $apiUrl
adb install -r .\build\app\outputs\flutter-apk\app-debug.apk
```

Health should return HTTP 200 and exactly `{"status":"ok"}`. The unauthenticated passkey request should return HTTP 401. The build uses `flutter build apk --debug "--dart-define=ADMIN_API_URL=$apiUrl"`. Both the admin client and session-revocation client read the compile-time URL. Build again and reinstall whenever the tunnel hostname changes.

Quick Tunnels are for development and testing. The URL is temporary and changes on restart. Availability depends on the Windows machine staying powered on and both processes running. Quick Tunnels have no uptime guarantee. They support up to 200 in-flight requests, with HTTP 429 for further requests, and are unsuitable for permanent production hosting. [Cloudflare Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/)

## 3. Verify the APK and release Digital Asset Links

Run the Android SDK's `apksigner.bat verify --print-certs` against the built APK. Confirm a single Android Debug signing certificate and compare its SHA-256 to the fingerprint above (ignoring colons and case). Check that `aapt dump badging` reports `com.example.fyp_foreseeme`. The RP ID is `foreseeme-83587.web.app` regardless of the Quick Tunnel hostname. WebAuthn checks the exact Android origin derived from the certificate SHA-256. [Android passkey setup](https://developer.android.com/identity/passkeys/create-passkeys)

Prepare the ignored local file `public/.well-known/assetlinks.json` using the [Digital Asset Links statement](admin_passkey_runbook.md#signing-and-firebase-hosting) and the verified evaluation fingerprint. The USB launcher reads its signer from this file. Before publishing an explicitly approved evaluation association, confirm the session-isolation tests pass, review the current Hosting source and preserve existing site files. Use the separate ignored `firebase.hosting.local.json` configuration described in the signing runbook. Remove the debug association from Hosting when evaluation ends. Distribution requires the approved distribution certificate.

```powershell
curl.exe -i https://foreseeme-83587.web.app/.well-known/assetlinks.json
```

Expect HTTP 200 without a redirect, `application/json`, both relations in the statement, package `com.example.fyp_foreseeme` and the exact APK SHA-256. Verify that the APK includes the `asset_statements` metadata pointing to this URL. The evaluation association deliberately uses the shared project and RP. Keep the association time-limited and keep the debug signing key private. Distribution enrollment requires a separately verified distribution certificate and its own backend configuration.

The admin screens send their reads and writes to FastAPI. This workflow uses the existing live Firestore rules for ordinary client operations and requires no rules release.

## 4. Evaluate enrollment, access and logout

1. With explicit approval for a live evaluation, have the operator independently verify an existing email-verified administrator and issue a UID-bound enrollment code using the project's existing [enrollment procedure](admin_passkey_runbook.md#initial-enrollment-and-recovery). Issuance and enrollment write to the shared Firebase project. Keep the ten-minute code private. Exercise other write scenarios in demo emulators or with fixtures.
2. Sign in on Android, open **Administrator passkeys**, enter the code and finish Credential Manager registration. Confirm elevation in the separate passkey prompt and open the admin dashboard. Confirm an ordinary account cannot access admin data.
3. In demo emulators, verify the admin writes, audit records, protected accounts, invalid input, and denied operations with missing or stale elevation. Use only independently authorized operations for a live demonstration.
4. Test global logout with the backend up, then with the API down, tunnel stopped, tunnel restarted with a different URL, a backend error and a delayed revocation acknowledgement. Only HTTP 204 confirms global server revocation. Local cleanup still runs on failure and the app reports unconfirmed revocation. The client retries transport failure or HTTP 503 once with a six-second timeout per request. Use the demo environment or mocks for failure tests rather than interrupting a live operation.
5. Press Ctrl+C in the tunnel window and then in the API window. Close the evaluation shells to clear their process settings. After changing a hostname, rebuild before repeating device tests.

## Troubleshooting

| Symptom | Check or action |
| --- | --- |
| ADC login or identity check fails | Re-run `gcloud auth application-default login` as the intended developer with the default email scope. Confirm this shell uses the gcloud user credential and its quota project. Check `serviceusage.services.use` if setting the quota project fails. |
| Firebase project mismatch | Check the Android Firebase config, `FIREBASE_PROJECT_ID`, `GCLOUD_PROJECT`, `GOOGLE_CLOUD_PROJECT` and `GOOGLE_CLOUD_QUOTA_PROJECT`. Select `foreseeme-83587` consistently. |
| Firestore permission denial | Check the default database and the ADC user's `datastore.entities.get` permission. Additional existing Firestore write permissions are needed for authorized administrative operations. Run write tests in the demo emulators. |
| Firebase Auth permission denial | Check `firebaseauth.users.get` and the Identity Toolkit API. If Firebase rejects the default gcloud OAuth client, use an approved Desktop OAuth client with `gcloud auth application-default login --client-id-file <DESKTOP_OAUTH_CLIENT_FILE>`, then set the quota project and rerun the preflight. [Firebase local Auth ADC](https://firebase.google.com/docs/admin/setup#test-with-gcloud-end-user-credentials) |
| Tunnel fails | Check that `cloudflared` is on PATH, the API is running locally and the network permits Cloudflare outbound connections. Run without a named tunnel configuration or Access email settings. |
| HTTPS proxy rejection | The API should reject direct HTTP. Through the tunnel use its HTTPS URL and verify Uvicorn trusts the immediate IPv4 loopback peer and sees Cloudflare's `X-Forwarded-Proto: https`. |
| Passkey challenge expired | Start a fresh challenge and respond within two minutes. Sign in again if the primary-authentication window has expired. |
| Digital Asset Links HTTP 404 | Check the separately authorized Hosting release, `.well-known` directory placement and Hosting ignore rules. The file must be served from the RP host. |
| Android certificate mismatch | Read SHA-256 from the installed build's matching APK and confirm the package, published association and `ADMIN_PASSKEY_EVALUATION_CERT_SHA256`. Restart the API after updating its configuration. |
| Cold start or network timeout | Check tunnel and API processes, rebuild for a restarted tunnel and retry via a new challenge when needed. Treat logout as unconfirmed without the server acknowledgement. |
