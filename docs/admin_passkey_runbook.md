# ForeSeeMe administrator passkeys

For the Windows Spark evaluation with a loopback API and a temporary Quick Tunnel, use the [local evaluation runbook](admin_free_evaluation_runbook.md). This runbook covers distribution and the existing emulator procedure.

## Audit and authorization

The old administrator enrollment dialog called Firebase TOTP enrollment APIs that require native Firebase MFA support. The Flutter administrator repository, FastAPI `verify_admin`, and Firestore `isAdmin()` all depended on `firebase.sign_in_second_factor` being `phone` or `totp`. Profile and admin error messaging depended on `mfa-required`. Firebase password and Google sign-in can still present the existing phone or TOTP resolver if Firebase returns a native second-factor challenge for a previously enrolled account. Handle those accounts individually before cutover if they cannot complete primary sign-in. The passkey feature does not alter those Firebase enrollments.

| Entry point | Authorization and data path |
| --- | --- |
| Profile and admin navigation | The default Firebase Auth session supplies the original UID and role. The admin shell and its dashboard, override, content, article editor, users, user detail and activity screens require an elevated session. The router still handles normal sign-in, email verification and profile setup. |
| Admin reads | Dashboard metrics, user directory, article list, city overrides and activity log use the HTTPS Admin API. User-facing articles and risk overrides still use Firestore under their existing rules. |
| Admin writes | Article save, override set/clear, account operations and invitations go through the same API. The service checks the live Auth role, Firestore cutoff and passkey session, then applies operation rate limits, validators, protected account checks and audit transactions. |
| Logout | The app clears its local admin session and signs out of Firebase and Google. Its global logout endpoint records the Firestore cutoff and revokes Firebase refresh tokens for that UID. |

Initial passkey enrollment requires an independently issued operator code and a recent verified primary Firebase login. Passkey authentication verifies the Android origin, RP ID hash, challenge, ownership, signature, presence, verification flag and signature counter. The transaction consumes the challenge, updates the public credential and writes the audit event. FastAPI rechecks the signed Firebase token and elevates the server-held session bound to the original UID, sign-in time and provider for at most five minutes. The app sends the opaque session handle with its Firebase token. The backend keeps only the handle digest in a single process and rechecks the live claim and session on every privileged request. Restarting the API ends its outstanding sessions.

## Signing and Firebase Hosting

1. Confirm ownership of the `foreseeme-83587.web.app` Hosting site and check its current content. If the site already serves files, stage its existing source with the asset-links addition so the Hosting release preserves them.
2. Obtain the approved **distribution** APK and run `apksigner verify --print-certs path/to/distribution.apk`. For Google Play use the Play App Signing certificate and verify against a Play-distributed APK. The checkout's release Gradle configuration currently uses debug signing for local builds. Produce the distribution artifact using the approved signing pipeline and exclude debug and upload-only certificates from production association.
3. For an approved distribution release, stage the following statement at `public/.well-known/assetlinks.json` after verifying the distribution certificate. This local file is Git-ignored. Use the same colon-delimited SHA-256 digest as Render's `ADMIN_PASSKEY_ANDROID_CERT_SHA256`. The backend derives the Android origin by base64url-encoding those 32 bytes without padding and prefixing `android:apk-key-hash:`.

   ```json
   [
     {
       "relation": [
         "delegate_permission/common.handle_all_urls",
         "delegate_permission/common.get_login_creds"
       ],
       "target": {
         "namespace": "android_app",
         "package_name": "com.example.fyp_foreseeme",
         "sha256_cert_fingerprints": ["<APPROVED_COLON_DELIMITED_SHA256>"]
       }
     }
   ]
   ```

4. Keep the Android application's `asset_statements` metadata pointing to the string resource that includes this Hosting URL. Configure Hosting separately in an ignored `firebase.hosting.local.json` at the repository root:

   ```json
   {
     "hosting": {
       "site": "foreseeme-83587",
       "public": "public",
       "ignore": ["firebase.json", "**/node_modules/**"]
     }
   }
   ```

   Review every file in the local Hosting source before an authorized release. Run `firebase deploy --config firebase.hosting.local.json --only hosting --project foreseeme-83587` and verify HTTP 200, JSON content, exact package, both relations and the approved digest at `https://foreseeme-83587.web.app/.well-known/assetlinks.json`.
5. Keep debug associations on a different development Hosting domain and a separate test build. Local backend development requires both emulators on loopback, `FIREBASE_PROJECT_ID=demo-foreseeme`, `FIRESTORE_AUTH_MODE=emulator`, `ADMIN_PASSKEY_DEV_RP_ID` set to the distinct development `web.app` host, and `ADMIN_PASSKEY_DEV_CERT_SHA256` set to that development APK's digest. Use a test client configured for the demo emulators. The production service ignores the development variables. [Android passkey setup](https://developer.android.com/identity/passkeys)

## Render and Google federation

1. Connect `Haseebmzahid/ForeSEEME` to the approved Render workspace. Create a separate Python Web Service from `render.yaml` on the chosen release branch. Keep automatic deploys off. The blueprint uses root `backend`, build `pip install -r requirements.txt`, start `uvicorn app.admin_api:app --host 0.0.0.0 --port $PORT`, and liveness path `/healthz`. Record the exact workspace, environment and service IDs. If a service ID is needed before filling the Blueprint prompts, create the Web Service manually with the same settings and configure its environment after the service exists.
2. In Google Cloud project `foreseeme-83587`, an authorized operator creates a dedicated runtime service account and enables IAM, Security Token Service and IAM Service Account Credentials APIs as required by Render. Verify the Firebase Auth and Firestore APIs are already available. If any required API is blocked by the project's no-billing constraints, stop the cutover. Use managed federation and create no service-account keys.
3. Create a global workload identity pool and OIDC provider. Set issuer `https://oidc.render.com/{WORKSPACE_ID}`, default audience and mapping `google.subject=assertion.sub`. Set the exact CEL condition `assertion.sub == 'workspace:{WORKSPACE_ID}:environment:{ENVIRONMENT_ID}:service:{SERVICE_ID}'`. Use the literal `default` for a service outside a named environment.
4. Grant `roles/iam.workloadIdentityUser` **on the service account** to `principal://iam.googleapis.com/projects/{PROJECT_NUMBER}/locations/global/workloadIdentityPools/{POOL_ID}/subject/workspace:{WORKSPACE_ID}:environment:{ENVIRONMENT_ID}:service:{SERVICE_ID}`. Use the project number in the principal and keep the binding resource-scoped.
5. Grant a custom runtime role containing `firebaseauth.users.get`, `firebaseauth.users.create`, `firebaseauth.users.update` and `firebaseauth.users.delete` for revocation checks, live role lookup, invitation creation and existing account operations. For Firestore, use a custom role with `datastore.entities.get`, `datastore.entities.list`, `datastore.entities.create`, `datastore.entities.update`, `datastore.entities.delete`, and `datastore.databases.get` for the existing projections, batch/transaction operations and challenge deletion. Verify permissions against the actual SDK calls in a test project. Scope the Firestore role to the default database where IAM conditions support it. Firestore IAM does not enforce collection-level application authorization. The runtime does not need Owner, Editor, role-management permissions or a key file. [Firestore IAM permissions](https://cloud.google.com/firestore/docs/security/iam) · [Firebase IAM permissions](https://firebase.google.com/docs/projects/iam/permissions)
6. Set `GCP_WORKLOAD_IDENTITY_PROVIDER=projects/{PROJECT_NUMBER}/locations/global/workloadIdentityPools/{POOL_ID}/providers/{PROVIDER_ID}`, `GCP_SERVICE_ACCOUNT_EMAIL={RUNTIME_SERVICE_ACCOUNT_EMAIL}` and the confirmed `ADMIN_PASSKEY_ANDROID_CERT_SHA256` in Render. Keep the blueprint's `FIREBASE_PROJECT_ID=foreseeme-83587`, `GOOGLE_CLOUD_PROJECT=foreseeme-83587`, `FIRESTORE_AUTH_MODE=wif` and `ADMIN_PASSKEY_RP_ID=foreseeme-83587.web.app`. Render supplies `GOOGLE_APPLICATION_CREDENTIALS` pointing to the federated configuration. Keep one API worker for process-local sessions.
7. If the existing invitation endpoint is used, copy its approved `ADMIN_INVITATION_API_KEY` setting through the Render dashboard. Preserve existing web clients using `ADMIN_WEB_ORIGINS` and coordinate the client `ADMIN_API_URL`, session revocation and push registration endpoints before cutover. Deploy manually. Verify `/healthz`, a denied unauthenticated POST over HTTPS, and a nonproduction signed-APK end-to-end passkey exchange with the same WIF and TLS proxy setup. A healthy `/healthz` indicates the process is running. The admin transport rejects cleartext on protected endpoints. If TLS termination reaches Uvicorn as HTTP, set `FORWARDED_ALLOW_IPS` to Render's verified proxy addresses for the service and verify the proxy overwrites untrusted forwarding headers.
8. Release the approved Android build using `--dart-define=ADMIN_API_URL=https://<approved-render-service>` and the team's existing release settings. Coordinate FastAPI and Android rollout. Evaluate any Firestore rules migration separately and deploy it only after approval and rehearsal. Existing builds with the native-MFA gate will need to update. [Render managed OIDC](https://render.com/docs/oidc)

Render managed OIDC requires a **Pro workspace or higher**, even where Free compute is available. Render Free compute sleeps after 15 minutes without inbound traffic and may take about one minute to resume. A timeout may require starting a new request or signing in again to renew the primary-auth window. A cold start can also exceed the existing global logout timeout. In that case the app clears local sessions and reports that remote revocation could not be confirmed. No periodic traffic is needed. [Render Free limits](https://render.com/docs/free) · [Render OIDC workspace requirement](https://render.com/docs/oidc)

## Initial enrollment and recovery

- Confirm the requester's identity through an independent channel and record the approval ticket and verified Firebase UID. From `backend`, use authorized short-lived operator ADC and run `python -m scripts.issue_admin_passkey_code --project foreseeme-83587 --uid <UID> --ticket <APPROVAL_ID>`. Run in a private terminal and deliver the displayed code over the approved private channel. The code expires in ten minutes, is stored only as a hash, and is consumed by successful registration. The administrator signs in, opens **Administrator passkeys**, enters the code, creates the passkey and verifies it in a separate Android prompt.
- Register a backup while elevated. Store it independently and test it through the Android prompt before relying on it. Revocation requires a verified administrator session and a remaining passkey. A successful revocation ends existing administrator elevations for the UID.
- If all passkeys are lost, independently verify the administrator and obtain recovery approval. Repeat the operator command with `--recover`. The transaction invalidates current passkeys, writes the cutoff and records the recovery approval. Have the administrator sign in again, enter the replacement code and enroll. An interrupted recovery without any remaining credentials uses a fresh initial enrollment code after a new approval. Continue to use the existing `set_admin_claim.py` procedure for role removal so it writes the cutoff before changing Auth.
- Consider a Firestore TTL policy on `adminPasskeyChallenges.expiresAt` only if it is available under the project's billing constraints. Otherwise use approved operator housekeeping for expired records. Expiry is enforced by the API regardless of deletion. Retain enough audit history for incident review.

## Verification before cutover

Run these commands from the repository root. Set `FIREBASE_PROJECT_ID=demo-foreseeme` in the shell before the final command. If emulator ports are occupied, use a temporary copy of the emulator config on unused loopback ports.

```text
flutter analyze lib test
flutter test test/features/admin test/features/auth test/features/profile
flutter build apk --debug
python -m pytest backend/tests -q
npm --prefix test_rules test
firebase emulators:exec --only auth,firestore --project demo-foreseeme "python -m pytest backend/tests/test_admin_emulator.py backend/tests/test_admin_passkeys.py backend/tests/test_firestore_runtime.py -q"
```

Verify on a device using an approved signed APK and the published Digital Asset Links. Check enrollment, backup use, cancellation, network retry, expiry without token refresh, account switch, credential revocation and global logout. After a passkey assertion, open all five admin destinations and confirm reads succeed through the API. Test live role removal, expired sessions and account operations in the demo emulators before any distribution rollout. Compare ordinary user sign-in, Google sign-in and normal app data access.
